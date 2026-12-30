//! Dibuja el montaje encima de una imagen de la escena.

use edilpir_kernels::montage::{Layer, Place, Reel};
use edilpir_kernels::tasks::Pool;
use edilpir_raster::Image;
use edilpir_scene::{Clip, ClipKind, Timeline};

/// Forma de mezclarse de lo que solo se ve en los nodos de la composición.
const ONLY_NODES: u32 = 4;

/// Lo que ya está abierto. Abrir una imagen o un fotograma cuesta mucho más que ponerlo.
#[derive(Default)]
pub struct Montage {
    layers: Vec<Kept>,
    reels: Vec<(Same, Result<Reel, String>)>,
    /// Lo que no se ha podido enseñar la última vez.
    problem: Option<String>,
}

/// Dónde está un archivo en memoria. Con él se guarda una copia, así que no puede haber otro
/// en el mismo sitio.
struct Same(Clip);

impl Same {
    fn is(&self, clip: &Clip) -> bool {
        std::ptr::eq(self.0.data(), clip.data())
    }
}

struct Kept {
    of: Same,
    key: Key,
    layer: Layer,
    solid: bool,
    used: bool,
}

/// De qué depende lo que se ve, además del archivo.
#[derive(Clone, Debug, PartialEq)]
enum Key {
    /// Fotograma de su vídeo, y cuánto fondo se quita.
    Picture(usize, f32),
    Title(String, usize, [f32; 3]),
}

/// Un rectángulo de la imagen, en píxeles.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Stage {
    pub at: [f32; 2],
    pub size: [f32; 2],
}

impl Stage {
    pub fn whole((width, height): (usize, usize)) -> Stage {
        Stage { at: [0.0; 2], size: [width as f32, height as f32] }
    }

    /// Lo que se verá al exportar con proporciones `shape` en una vista de otra forma: la
    /// misma altura, y centrado.
    pub fn within((width, height): (usize, usize), shape: (usize, usize)) -> Stage {
        let wide = height as f32 * shape.0 as f32 / shape.1.max(1) as f32;
        Stage { at: [(width as f32 - wide) * 0.5, 0.0], size: [wide, height as f32] }
    }
}

impl Montage {
    pub fn problem(&self) -> Option<&str> {
        self.problem.as_deref()
    }

    /// Pone sobre `image` lo que se ve en un fotograma.
    pub fn draw(&mut self, timeline: &Timeline, frame: u32, stage: Stage, pool: &Pool, image: &mut Image) {
        self.problem = None;
        self.start();
        for clip in seen(timeline, frame) {
            if let Err(error) = self.lay(&clip, timeline.fps, frame, stage, pool, image) {
                self.problem = Some(format!("«{}»: {error}", clip.name()));
            }
        }
        self.finish(timeline);
    }

    pub(crate) fn start(&mut self) {
        self.layers.iter_mut().for_each(|k| k.used = false);
    }

    /// Suelta lo que no se ha usado desde `start`.
    pub(crate) fn finish(&mut self, timeline: &Timeline) {
        self.layers.retain(|k| k.used);
        self.reels.retain(|(of, _)| timeline.clips.iter().any(|c| of.is(c)));
    }

    /// Solo lo que hay en un sitio del montaje, en `0xAARRGGBB`. `None` si entonces no se ve.
    pub(crate) fn alone(&mut self, timeline: &Timeline, which: usize, frame: u32, stage: Stage, size: (usize, usize), pool: &Pool) -> Result<Option<Vec<u32>>, String> {
        let Some(clip) = timeline.clips.get(which).filter(|c| c.strength(frame, timeline.fps) > 0.0) else { return Ok(None) };
        let mut clip = clip.posed(frame);
        clip.blend = 0;
        if clip.strength(frame, timeline.fps) <= 0.0 {
            return Ok(None);
        }
        // Lo que cambia de un fondo negro a uno blanco es lo que deja ver.
        let mut both = [0, 0xFF_FFFF].map(|back| {
            let mut image = Image::new(size.0, size.1);
            image.pixels_mut().fill(back);
            image
        });
        for image in &mut both {
            self.lay(&clip, timeline.fps, frame, stage, pool, image).map_err(|e| format!("«{}»: {e}", clip.name()))?;
        }
        let [dark, light] = &both;
        let lift = |(d, l): (&u32, &u32)| {
            let cover = 255 - (l >> 8 & 255).saturating_sub(d >> 8 & 255);
            let part = |shift: u32| ((d >> shift & 255) * 255 + cover / 2).checked_div(cover).unwrap_or(0).min(255) << shift;
            cover << 24 | part(16) | part(8) | part(0)
        };
        Ok(Some(dark.pixels().iter().zip(light.pixels()).map(lift).collect()))
    }

    /// Si en un fotograma algo tapa la escena entera: entonces no hace falta calcularla.
    pub fn hides(&mut self, timeline: &Timeline, frame: u32, size: (usize, usize)) -> bool {
        let stage = Stage::whole(size);
        seen(timeline, frame).any(|clip| {
            if clip.kind() == ClipKind::Title || clip.blend != 0 || clip.strength(frame, timeline.fps) < 1.0 {
                return false;
            }
            let Ok((solid, shape)) = self.open(&clip, timeline.fps, frame, stage).map(|i| match i {
                Some(i) => (self.layers[i].solid, self.layers[i].layer.size()),
                None => (true, size),
            }) else {
                return false;
            };
            let p = place(&clip, shape, timeline.fps, frame, stage);
            solid && (0..2).all(|k| p.at[k] <= 0.01 && p.at[k] + p.size[k] >= stage.size[k] - 0.01)
        })
    }

    fn lay(&mut self, clip: &Clip, fps: u32, frame: u32, stage: Stage, pool: &Pool, image: &mut Image) -> Result<(), String> {
        let size = (image.width(), image.height());
        let found = self.open(clip, fps, frame, stage)?;
        if let Some(i) = found {
            let layer = &self.layers[i].layer;
            layer.draw(pool, image.pixels_mut(), size, &place(clip, layer.size(), fps, frame, stage));
        } else {
            let place = place(clip, (stage.size[0] as usize, stage.size[1] as usize), fps, frame, stage);
            Layer::card(clip.color).draw(pool, image.pixels_mut(), size, &place);
        }
        Ok(())
    }

    /// Lo abre, si no lo está. `None` si es un color. Devuelve su sitio en `layers`.
    fn open(&mut self, clip: &Clip, fps: u32, frame: u32, stage: Stage) -> Result<Option<usize>, String> {
        let key = match clip.kind() {
            ClipKind::None | ClipKind::Card => return Ok(None),
            ClipKind::Picture => Key::Picture(0, clip.key),
            ClipKind::Film => {
                let reel = self.reel(clip)?;
                let at = (clip.moment(frame, fps) * reel.rate + 1e-3).max(0.0) as usize;
                Key::Picture(at.min(reel.frames.len() - 1), clip.key)
            }
            ClipKind::Title => {
                // A la mayor altura que va a tener, para que no se vea borroso al crecer.
                let tall = clip.largest() * stage.size[1];
                Key::Title(clip.name().into(), (tall.round() as usize).clamp(4, 2048), clip.color)
            }
        };
        if let Some(i) = self.layers.iter().position(|k| k.key == key && (clip.kind() == ClipKind::Title || k.of.is(clip))) {
            self.layers[i].used = true;
            return Ok(Some(i));
        }
        let layer = match &key {
            Key::Picture(at, key) => {
                if clip.kind() == ClipKind::Film { self.reel(clip)?.frame(clip.data(), *at, *key)? } else { Layer::picture(clip.data(), *key)? }
            }
            Key::Title(text, height, color) => {
                let font = edilpir_platform::font_file().ok_or("no hay ninguna letra TrueType instalada")?;
                Layer::title(font, *height, text, *color)?
            }
        };
        let solid = layer.is_solid();
        self.layers.push(Kept { of: Same(clip.clone()), key, layer, solid, used: true });
        Ok(Some(self.layers.len() - 1))
    }

    fn reel(&mut self, clip: &Clip) -> Result<&mut Reel, String> {
        let i = self.reels.iter().position(|(of, _)| of.is(clip)).unwrap_or_else(|| {
            self.reels.push((Same(clip.clone()), Reel::open(clip.data())));
            self.reels.len() - 1
        });
        self.reels[i].1.as_mut().map_err(|e| e.clone())
    }
}

/// Lo que se ve en un fotograma, de abajo arriba, sin lo que solo es para los nodos.
fn seen(timeline: &Timeline, frame: u32) -> impl Iterator<Item = Clip> {
    timeline.clips.iter().filter(move |c| c.is_seen(frame) && c.blend != ONLY_NODES).map(move |c| c.posed(frame)).filter(move |c| c.strength(frame, timeline.fps) > 0.0)
}

/// Dónde cae algo que mide `size` píxeles.
fn place(clip: &Clip, size: (usize, usize), fps: u32, frame: u32, stage: Stage) -> Place {
    let (w, h) = (size.0.max(1) as f32, size.1.max(1) as f32);
    let [wide, tall] = stage.size;
    let fit = if clip.kind() == ClipKind::Title { tall / h } else { (wide / w).min(tall / h) };
    let fit = fit * clip.size * clip.growth(frame);
    let size = [w * fit, h * fit];
    let at = [0, 1].map(|k| stage.at[k] + clip.at[k] * stage.size[k] - size[k] * 0.5);
    Place { at, size, opacity: clip.strength(frame, fps), blend: clip.blend.min(3) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_scene::{Scene, encode_png};

    #[test]
    fn clips_cover_what_they_should() {
        let pool = Pool::new(3);
        let mut scene = Scene::default();
        // Mitad roja y mitad verde, dos veces más ancha que alta.
        let pixels: Vec<u32> = (0..200).map(|i| if i % 20 < 10 { 0xFF0000 } else { 0x00FF00 }).collect();
        let photo = Clip::picture("Foto", &encode_png(20, 10, &pixels), 10, 10).unwrap();
        let photo = scene.add_clip(photo).unwrap();
        let mut montage = Montage::default();
        let size = (80, 40);
        let at = |montage: &mut Montage, scene: &Scene, frame, stage| {
            let mut image = Image::new(size.0, size.1);
            image.pixels_mut().fill(0x0000FF);
            montage.draw(&scene.timeline, frame, stage, &pool, &mut image);
            assert!(montage.problem().is_none());
            [(4, 20), (24, 20), (56, 20), (76, 20)].map(|(x, y): (usize, usize)| image.pixels()[y * size.0 + x])
        };
        let all = Stage::whole(size);
        assert_eq!(at(&mut montage, &scene, 9, all), [0xFF; 4]);
        assert_eq!(at(&mut montage, &scene, 10, all), [0xFF0000, 0xFF0000, 0x00FF00, 0x00FF00]);
        assert!(montage.hides(&scene.timeline, 10, size) && !montage.hides(&scene.timeline, 20, size));
        // Con claves, de un lado al otro.
        let mut moving = scene.clone();
        let keys = &mut moving.timeline.clips[photo].keys;
        keys.set(10, [1.0, -0.5, 0.5, 1.0, 0.0, 1.0, 1.0, 1.0]);
        keys.set(18, [1.0, 1.0, 0.5, 1.0, 0.0, 1.0, 1.0, 1.0]);
        assert_eq!(at(&mut montage, &moving, 10, all), [0xFF; 4]);
        assert_eq!(at(&mut montage, &moving, 18, all), [0xFF, 0xFF, 0xFF0000, 0xFF0000]);
        assert!(!montage.hides(&moving.timeline, 10, size));
        // A la mitad y a un lado, y a través de otro color.
        scene.timeline.clips[photo].size = 0.5;
        assert_eq!(at(&mut montage, &scene, 10, all), [0xFF, 0xFF0000, 0x00FF00, 0xFF]);
        assert!(!montage.hides(&scene.timeline, 10, size));
        scene.timeline.clips[photo].key = 0.4;
        assert_eq!(at(&mut montage, &scene, 10, all)[1..3], [0xFF, 0x00FF00]);
        // En una vista más ancha que lo que se exporta, va centrado.
        (scene.timeline.clips[photo].size, scene.timeline.clips[photo].key) = (1.0, 0.0);
        assert_eq!(at(&mut montage, &scene, 10, Stage::within(size, (40, 40))), [0xFF, 0xFF0000, 0x00FF00, 0xFF]);
        assert_eq!(Stage::within(size, (40, 40)), Stage { at: [20.0, 0.0], size: [40.0; 2] });
        // Un fundido a negro por encima de todo.
        let mut black = Clip::card([0.0; 3], 10, 10);
        black.rise = 10.0 / 24.0;
        scene.add_clip(black).unwrap();
        let halfway = at(&mut montage, &scene, 14, all)[0];
        assert!((halfway >> 16).abs_diff(140) <= 2 && halfway & 0xFFFF == 0, "{halfway:06x}");
        if edilpir_platform::font_file().is_some() {
            let mut title = Clip::title("HHHHHHHH", 0, 5);
            title.size = 1.0;
            scene.add_clip(title).unwrap();
            let mut image = Image::new(size.0, size.1);
            montage.draw(&scene.timeline, 0, all, &pool, &mut image);
            let lit = image.pixels().iter().filter(|p| **p == 0xFFFFFF).count();
            // Unas letras son más finas que otras.
            assert!((200..2000).contains(&lit), "{lit}");
        }
    }
}
