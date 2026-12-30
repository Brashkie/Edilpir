//! Los sonidos de la animación.

use crate::store::{Samples, Text};
use crate::{Scene, Timeline};
use edilpir_kernels::sound::{Clip, RATE, Voice, mix};

/// Los que caben en una escena.
pub const MOST: usize = 16;
/// Diez minutos en estéreo.
const LONGEST: usize = 60 * 10 * 48_000 * 2;

/// Un sonido y cuándo empieza. Sin muestras, el hueco está libre. Coincide con el de
/// `native/scene.zig`.
#[derive(Clone, Debug, Default, PartialEq)]
#[repr(C)]
pub struct Sound {
    pub(crate) name: Text,
    pub(crate) samples: Samples,
    pub(crate) channels: u32,
    pub(crate) rate: u32,
    /// Fotograma en el que empieza.
    pub start: u32,
    pub volume: f32,
    /// En segundos: lo que se salta del comienzo, lo que suena (0, hasta el final), lo que
    /// tarda en subir y lo que tarda en apagarse.
    pub skip: f32,
    pub keep: f32,
    pub rise: f32,
    pub fall: f32,
}

impl Sound {
    pub fn new(name: &str, clip: &Clip, start: u32) -> Result<Sound, String> {
        if clip.samples.len() > LONGEST {
            return Err("el sonido es demasiado largo: como mucho, diez minutos".into());
        }
        if clip.samples.is_empty() || !(1..=2).contains(&clip.channels) || clip.rate == 0 {
            return Err("el sonido está vacío".into());
        }
        Ok(Sound {
            name: name.into(),
            samples: Samples::from(&clip.samples[..]),
            channels: clip.channels,
            rate: clip.rate,
            start,
            volume: 1.0,
            ..Sound::default()
        })
    }

    pub fn is_empty(&self) -> bool {
        self.samples.is_empty()
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    /// Lo que suena, en segundos.
    pub fn length(&self) -> f64 {
        self.part().len() as f64 / f64::from(self.channels.max(1)) / f64::from(self.rate.max(1))
    }

    /// Las muestras que suenan.
    fn part(&self) -> &[i16] {
        let (channels, rate) = (self.channels.max(1) as usize, f64::from(self.rate));
        let all = self.samples.len() / channels;
        let from = ((f64::from(self.skip) * rate).round() as usize).min(all);
        let count = if self.keep > 0.0 { (f64::from(self.keep) * rate).round() as usize } else { all };
        &self.samples[from * channels..][..count.min(all - from) * channels]
    }
}

impl Timeline {
    pub fn has_sound(&self) -> bool {
        self.sounds.iter().any(|s| !s.is_empty())
    }

    /// Lo que suena desde un fotograma hasta que acaba el último: parejas a `RATE`.
    pub fn mixed(&self, from: u32) -> Vec<[i16; 2]> {
        let fps = f64::from(self.fps.max(1));
        let voices: Vec<Voice> = self
            .sounds
            .iter()
            .filter(|s| !s.is_empty())
            .map(|s| {
                let start = f64::from(s.start) / fps;
                Voice { samples: s.part(), channels: s.channels, rate: s.rate, start, volume: s.volume, rise: s.rise, fall: s.fall }
            })
            .collect();
        let at = |frame: u32| (f64::from(frame) / fps * f64::from(RATE)).round() as u64;
        mix(&voices, at(from), (at(self.end + 1).saturating_sub(at(from))) as usize)
    }
}

impl Scene {
    /// Añade un sonido. Devuelve su sitio.
    pub fn add_sound(&mut self, sound: Sound) -> Result<usize, String> {
        let free = self.timeline.sounds.iter().position(Sound::is_empty);
        let i = free.ok_or_else(|| format!("caben {MOST} sonidos: quita antes alguno"))?;
        self.timeline.sounds[i] = sound;
        Ok(i)
    }

    /// Parte un sonido en dos en un fotograma. Suena igual que antes. Devuelve el sitio del
    /// segundo.
    pub fn split_sound(&mut self, i: usize, frame: u32) -> Result<usize, String> {
        let fps = f64::from(self.timeline.fps.max(1));
        let sound = &self.timeline.sounds[i];
        let before = f64::from(frame.saturating_sub(sound.start)) / fps;
        if before <= 0.0 || before >= sound.length() {
            return Err("pon antes el fotograma actual dentro del sonido".into());
        }
        let before = before as f32;
        let keep = if sound.keep > 0.0 { sound.keep - before } else { 0.0 };
        let second = Sound { start: frame, skip: sound.skip + before, keep, rise: 0.0, ..sound.clone() };
        let at = self.add_sound(second)?;
        let first = &mut self.timeline.sounds[i];
        (first.keep, first.fall) = (before, 0.0);
        Ok(at)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sounds_are_saved_shared_and_mixed_at_their_frame() {
        let mut scene = Scene::default();
        scene.timeline.end = 47;
        let clip = Clip { samples: vec![1000; 8000], channels: 1, rate: 8000 };
        let at = scene.add_sound(Sound::new("Golpe", &clip, 12).unwrap()).unwrap();
        scene.timeline.sounds[at].volume = 0.5;
        assert!(scene.timeline.has_sound() && scene.timeline.sounds[at].length() == 1.0);
        let all = scene.timeline.mixed(0);
        assert_eq!((all.len(), all[RATE as usize / 2 - 10], all[RATE as usize / 2 + 10]), (2 * RATE as usize, [0, 0], [500, 500]));
        assert_eq!(scene.timeline.mixed(24)[..100], all[RATE as usize..][..100]);
        // Partido suena igual, y recortado, solo lo que queda.
        let mut cut = scene.clone();
        let second = cut.split_sound(at, 24).unwrap();
        assert!(cut.timeline.sounds[second].length() == 0.5 && cut.timeline.mixed(0) == all);
        assert!(cut.split_sound(at, 24).is_err());
        cut.timeline.sounds[second] = Sound::default();
        let left = cut.timeline.mixed(0);
        assert_eq!((left[RATE as usize - 10], left[RATE as usize + 10]), ([500, 500], [0, 0]));
        (scene.timeline.sounds[at].rise, scene.timeline.sounds[at].skip) = (0.5, 0.25);
        assert_eq!(scene.timeline.mixed(0)[RATE as usize * 3 / 4], [250, 250]);
        let path = std::env::temp_dir().join(format!("edilpir-sonido-{}.edil", std::process::id()));
        crate::save(&scene, &path).unwrap();
        let back = crate::load(&path);
        std::fs::remove_file(&path).unwrap();
        assert_eq!(back.unwrap().timeline, scene.timeline);
        for _ in 1..MOST {
            scene.add_sound(Sound::new("Otro", &clip, 0).unwrap()).unwrap();
        }
        assert!(scene.add_sound(Sound::new("Otro", &clip, 0).unwrap()).is_err());
        let copy = scene.clone();
        scene.timeline.sounds = Default::default();
        assert!(!scene.timeline.has_sound() && copy.timeline.sounds[at].name() == "Golpe");
    }
}
