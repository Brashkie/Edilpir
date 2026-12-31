//! El montaje: imágenes, vídeos, títulos y colores que se ven encima de la escena.

use crate::store::{Bytes, Text};
use crate::{Scene, Timeline, Track};
use edilpir_kernels::montage::{Layer, Reel};

/// Lo que cabe.
pub const MOST: usize = 24;
/// Un archivo mayor no cabría en el proyecto.
const LARGEST: usize = 512 << 20;

/// Lo que se puede animar: opacidad, centro, tamaño, fondo que se quita y color.
pub type Look = [f32; 8];

unsafe extern "C" {
    fn edilpir_clip_look(clip: *const Clip, frame: u32, out: *mut Look);
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u32)]
pub enum ClipKind {
    /// El hueco está libre.
    #[default]
    None,
    Picture,
    Film,
    Title,
    /// Un color liso.
    Card,
}

/// Algo del montaje. Los de después tapan a los de antes. Coincide con el de
/// `native/scene.zig`.
#[derive(Clone, Debug, Default, PartialEq)]
#[repr(C)]
pub struct Clip {
    /// De un título, lo que dice.
    pub(crate) name: Text,
    pub(crate) data: Bytes,
    /// Con claves, lo que dicen ellas y no los valores de abajo.
    pub keys: Track<8>,
    pub(crate) kind: ClipKind,
    /// En fotogramas.
    pub start: u32,
    pub length: u32,
    /// Normal, sumar, multiplicar, trama, o solo para los nodos de la composición.
    pub blend: u32,
    /// En segundos: lo que se salta del comienzo de un vídeo, y lo que tarda en aparecer y
    /// en irse.
    pub skip: f32,
    pub rise: f32,
    pub fall: f32,
    /// Lo que dura el vídeo entero.
    pub(crate) whole: f32,
    pub opacity: f32,
    /// Dónde cae su centro, de 0 a 1 desde arriba a la izquierda.
    pub at: [f32; 2],
    /// De un título, el alto de la letra en alturas de la imagen. De lo demás, 1 es lo más
    /// que cabe entero.
    pub size: f32,
    /// Cuánto crece mientras se ve.
    pub zoom: f32,
    /// Si no es 0, se quita el color de la esquina y los parecidos.
    pub key: f32,
    pub color: [f32; 3],
}

impl Clip {
    fn new(kind: ClipKind, name: &str, data: &[u8], start: u32, length: u32) -> Clip {
        let (name, data) = (name.into(), data.into());
        Clip { name, data, kind, start, length: length.max(1), opacity: 1.0, at: [0.5; 2], size: 1.0, color: [1.0; 3], ..Clip::default() }
    }

    /// Un PNG o un JPEG.
    pub fn picture(name: &str, data: &[u8], start: u32, length: u32) -> Result<Clip, String> {
        check(data)?;
        Layer::picture(data, 0.0)?;
        Ok(Clip::new(ClipKind::Picture, name, data, start, length))
    }

    /// Un vídeo, entero. Devuelve también lo que contiene.
    pub fn film(name: &str, data: &[u8], start: u32, fps: u32) -> Result<(Clip, Reel), String> {
        check(data)?;
        let mut reel = Reel::open(data)?;
        reel.frame(data, 0, 0.0)?;
        let whole = reel.frames.len() as f32 / reel.rate;
        let length = (whole * fps as f32).round().clamp(1.0, 100_000.0) as u32;
        Ok((Clip { whole, ..Clip::new(ClipKind::Film, name, data, start, length) }, reel))
    }

    pub fn title(text: &str, start: u32, length: u32) -> Clip {
        Clip { size: 0.14, ..Clip::new(ClipKind::Title, text, &[], start, length) }
    }

    pub fn card(color: [f32; 3], start: u32, length: u32) -> Clip {
        Clip { color, ..Clip::new(ClipKind::Card, "Color", &[], start, length) }
    }

    pub fn kind(&self) -> ClipKind {
        self.kind
    }

    pub fn is_empty(&self) -> bool {
        self.kind == ClipKind::None
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn rename(&mut self, name: &str) {
        self.name = name.into();
    }

    pub fn data(&self) -> &[u8] {
        &self.data
    }

    /// Los mismos datos, para usarlos en otro hilo sin copiarlos.
    pub fn share(&self) -> impl AsRef<[u8]> + Send + 'static {
        self.data.clone()
    }

    /// Lo que vale en un fotograma lo que se puede animar.
    pub fn look(&self, frame: u32) -> Look {
        let mut out = Look::default();
        // SAFETY: `Clip` es igual en los dos lados, y solo se lee.
        unsafe { edilpir_clip_look(self, frame, &mut out) };
        out
    }

    /// Cambia lo que se puede animar. Si tiene claves, en una.
    pub fn set_look(&mut self, look: Look, frame: u32) {
        if !self.keys.is_empty() && look != self.look(frame) {
            self.keys.set(self.near(frame), look);
        }
        self.adopt(look);
    }

    fn adopt(&mut self, look: Look) {
        let [opacity, x, y, size, key, r, g, b] = look;
        (self.opacity, self.at, self.size, self.key, self.color) = (opacity, [x, y], size, key, [r, g, b]);
    }

    /// Con sus valores puestos como en un fotograma.
    pub fn posed(&self, frame: u32) -> Clip {
        let mut clip = self.clone();
        clip.adopt(self.look(frame));
        clip
    }

    /// El fotograma de los que dura más cercano a otro.
    pub fn near(&self, frame: u32) -> u32 {
        frame.clamp(self.start, self.start + self.length.max(1) - 1)
    }

    /// Lo coloca en otro momento, con sus claves.
    pub fn move_to(&mut self, start: u32) {
        self.keys.slide(start as i32 - self.start as i32);
        self.start = start;
    }

    /// Lo más grande que llega a ser.
    pub fn largest(&self) -> f32 {
        let most = self.keys.keys().map(|k| k.1[3]).fold(0.0, f32::max);
        (if most > 0.0 { most } else { self.size }) * (1.0 + self.zoom.max(0.0))
    }

    /// Si se ve en un fotograma.
    pub fn is_seen(&self, frame: u32) -> bool {
        !self.is_empty() && frame >= self.start && frame - self.start < self.length
    }

    /// Lo opaco que está, contando con cómo aparece y se va.
    pub fn strength(&self, frame: u32, fps: u32) -> f32 {
        if !self.is_seen(frame) {
            return 0.0;
        }
        // En el centro del fotograma: así el primero ya se ve algo, y el último también.
        let at = |frames: u32| (frames as f32 + 0.5) / fps.max(1) as f32;
        let part = |time: f32, long: f32| if long > 0.0 { (time / long).min(1.0) } else { 1.0 };
        let (passed, left) = (at(frame - self.start), at(self.length - 1 - (frame - self.start)));
        self.opacity * part(passed, self.rise) * part(left, self.fall)
    }

    /// Lo que mide respecto a su tamaño: crece poco a poco.
    pub fn growth(&self, frame: u32) -> f32 {
        let part = frame.saturating_sub(self.start) as f32 / (self.length.max(2) - 1) as f32;
        1.0 + self.zoom * part.min(1.0)
    }

    /// En qué segundo de su vídeo está.
    pub fn moment(&self, frame: u32, fps: u32) -> f32 {
        self.skip + frame.saturating_sub(self.start) as f32 / fps.max(1) as f32
    }
}

fn check(data: &[u8]) -> Result<(), String> {
    if data.len() > LARGEST { Err("el archivo es demasiado grande: como mucho, 512 MB".into()) } else { Ok(()) }
}

impl Timeline {
    pub fn has_clips(&self) -> bool {
        self.clips.iter().any(|c| !c.is_empty())
    }
}

impl Scene {
    /// Lo añade encima de todo. Devuelve su sitio.
    pub fn add_clip(&mut self, clip: Clip) -> Result<usize, String> {
        // Los huecos quedan al final: el orden es el de cómo se tapan.
        let clips = &mut self.timeline.clips;
        clips.sort_by_key(Clip::is_empty);
        let i = clips.iter().position(Clip::is_empty).ok_or_else(|| format!("en el montaje caben {MOST} cosas: quita antes alguna"))?;
        clips[i] = clip;
        Ok(i)
    }

    /// Parte uno en dos en un fotograma. Se ve igual que antes. Devuelve el sitio del
    /// segundo.
    pub fn split_clip(&mut self, i: usize, frame: u32) -> Result<usize, String> {
        let fps = self.timeline.fps;
        let clip = &self.timeline.clips[i];
        if !clip.is_seen(frame) || frame == clip.start {
            return Err("pon antes el fotograma actual dentro de lo que quieres partir".into());
        }
        let (before, middle) = (frame - clip.start, clip.growth(frame));
        let end = clip.growth(clip.start + clip.length - 1);
        let mut second = Clip {
            start: frame,
            length: clip.length - before,
            skip: clip.moment(frame, fps),
            rise: 0.0,
            size: clip.size * middle,
            zoom: end / middle - 1.0,
            ..clip.clone()
        };
        second.keys.grow(3, middle);
        let last = clip.growth(frame - 1);
        let at = self.add_clip(second)?;
        let first = &mut self.timeline.clips[i];
        (first.length, first.fall, first.zoom) = (before, 0.0, last - 1.0);
        // Justo encima del primero, y no de todo lo demás.
        self.timeline.clips[i + 1..=at].rotate_right(1);
        self.renumber_clips(|n| if n as usize > i + 1 { n + 1 } else { n });
        Ok(i + 1)
    }

    /// Lo quita. Los demás se juntan, para que los huecos queden al final.
    pub fn remove_clip(&mut self, i: usize) {
        self.timeline.clips[i] = Clip::default();
        self.timeline.clips.sort_by_key(Clip::is_empty);
        let gone = i as u32 + 1;
        self.renumber_clips(|n| if n == gone { 0 } else { n - (n > gone) as u32 });
    }

    /// Pone uno encima de los demás. Devuelve su nuevo sitio.
    pub fn raise_clip(&mut self, i: usize) -> usize {
        let clips = &mut self.timeline.clips;
        let last = clips.iter().rposition(|c| !c.is_empty()).unwrap_or(i).max(i);
        clips[i..=last].rotate_left(1);
        let (from, to) = (i as u32 + 1, last as u32 + 1);
        self.renumber_clips(|n| if n == from { to } else { n - (n > from && n <= to) as u32 });
        last
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_kernels::files::{encode_png, write_jpeg};

    #[test]
    fn clips_are_saved_split_and_ordered() {
        let mut scene = Scene::default();
        let png = encode_png(2, 1, &[0xFF0000, 0x00FF00]);
        let picture = scene.add_clip(Clip::picture("Foto", &png, 10, 20).unwrap()).unwrap();
        let title = scene.add_clip(Clip::title("Año", 5, 30)).unwrap();
        scene.add_clip(Clip::card([0.0; 3], 0, 12)).unwrap();
        assert!(Clip::picture("Mal", &png[..20], 0, 1).is_err() && Clip::film("Mal", &png, 0, 24).is_err());
        let clip = &mut scene.timeline.clips[picture];
        (clip.rise, clip.fall, clip.zoom, clip.opacity) = (0.5, 0.25, 0.4, 0.8);
        let whole = clip.clone();
        assert!(whole.strength(9, 24) == 0.0 && whole.strength(30, 24) == 0.0 && whole.strength(23, 24) == 0.8);
        assert!((whole.strength(10, 24) - 0.8 / 24.0).abs() < 1e-6 && (whole.strength(29, 24) - 0.8 / 12.0).abs() < 1e-6);
        assert!(whole.growth(10) == 1.0 && (whole.growth(29) - 1.4).abs() < 1e-6);

        let path = std::env::temp_dir().join(format!("edilpir-montaje-{}.edil", std::process::id()));
        crate::save(&scene, &path).unwrap();
        let back = crate::load(&path);
        std::fs::remove_file(&path).unwrap();
        assert_eq!(back.unwrap().timeline, scene.timeline);

        // Partido se ve igual, y sigue debajo del título.
        assert!(scene.split_clip(picture, 10).is_err() && scene.split_clip(picture, 30).is_err());
        assert_eq!(scene.split_clip(picture, 24).unwrap(), picture + 1);
        assert_eq!(scene.timeline.clips[title + 1].name(), "Año");
        for frame in 0..40 {
            let seen: Vec<&Clip> = scene.timeline.clips[picture..=picture + 1].iter().filter(|c| c.is_seen(frame)).collect();
            assert_eq!(seen.len(), whole.is_seen(frame) as usize);
            for c in seen {
                assert!((c.strength(frame, 24) - whole.strength(frame, 24)).abs() < 1e-6);
                assert!((c.size * c.growth(frame) - whole.growth(frame)).abs() < 1e-5, "{frame}");
                assert!((c.moment(frame, 24) - whole.moment(frame, 24)).abs() < 1e-6);
            }
        }
        // Con claves también, y al moverlo van con él.
        let mut moving = whole.clone();
        moving.keys.set(12, [1.0, 0.1, 0.5, 1.0, 0.0, 1.0, 1.0, 1.0]);
        moving.keys.set(26, [0.2, 0.9, 0.5, 0.5, 0.0, 1.0, 1.0, 1.0]);
        moving.keys.set_ease(12, crate::Ease::Linear);
        assert!((moving.posed(19).at[0] - 0.5).abs() < 1e-6 && moving.look(29) == moving.look(26) && moving.largest() == 1.4);
        let mut later = moving.clone();
        later.move_to(15);
        assert_eq!(later.look(24), moving.look(19));
        later.set_look([0.5; 8], 24);
        assert!(later.keys.has(24) && later.look(24) == [0.5; 8] && !moving.keys.has(24));
        let mut cut = Scene::default();
        cut.add_clip(moving.clone()).unwrap();
        cut.split_clip(0, 20).unwrap();
        for frame in 10..30 {
            let half = cut.timeline.clips[(frame >= 20) as usize].posed(frame);
            let one = moving.posed(frame);
            assert!((half.size * half.growth(frame) - one.size * one.growth(frame)).abs() < 1e-5, "{frame}");
            assert!((half.at[0] - one.at[0]).abs() < 1e-6 && half.opacity == one.opacity);
        }
        let path = std::env::temp_dir().join(format!("edilpir-claves-{}.edil", std::process::id()));
        let keys = &mut cut.timeline.clips[1].keys;
        crate::Curves::set_slope(keys, 26, 1, crate::Side::In, Some(0.25));
        crate::save(&cut, &path).unwrap();
        let back = crate::load(&path);
        std::fs::remove_file(&path).unwrap();
        assert_eq!(back.unwrap().timeline, cut.timeline);

        assert_eq!(scene.raise_clip(0), 3);
        assert_eq!(scene.timeline.clips[3].name(), "Foto");
        while scene.add_clip(Clip::title("Otro", 0, 1)).is_ok() {}
        assert!(scene.timeline.clips.iter().all(|c| !c.is_empty()));
    }

    #[test]
    fn films_say_how_long_they_are() {
        let jpeg = write_jpeg(&[0x336699; 64], (8, 8), 90);
        let mut avi = Vec::from(*b"RIFF\0\0\0\0AVI LIST");
        avi.extend((4 + 8 + 56u32).to_le_bytes());
        avi.extend(b"hdrlstrh");
        let head = [56, u32::from_le_bytes(*b"vids"), 0, 0, 0, 0, 1, 12, 0, 0, 0, 0, 0, 0, 0];
        head.iter().for_each(|v: &u32| avi.extend(v.to_le_bytes()));
        let size = jpeg.len().next_multiple_of(2);
        avi.extend(b"LIST");
        avi.extend((4 + 3 * (8 + size) as u32).to_le_bytes());
        avi.extend(b"movi");
        for _ in 0..3 {
            avi.extend(b"00dc");
            avi.extend((jpeg.len() as u32).to_le_bytes());
            avi.extend(&jpeg);
            avi.resize(avi.len().next_multiple_of(2), 0);
        }
        let all = (avi.len() - 8) as u32;
        avi[4..8].copy_from_slice(&all.to_le_bytes());
        let (clip, mut reel) = Clip::film("Vídeo", &avi, 3, 24).unwrap();
        assert_eq!((clip.length, clip.whole, reel.frames.len(), reel.rate), (6, 0.25, 3, 12.0));
        assert!(reel.listen(&avi).is_none() && avi[reel.frames[2].clone()] == jpeg);
        assert_eq!(reel.frame(&avi, 9, 0.0).unwrap().size(), (8, 8));
    }
}
