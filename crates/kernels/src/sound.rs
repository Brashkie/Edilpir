//! Entrada segura a los sonidos del núcleo (`native/sound.zig`).

/// Instantes por segundo de la mezcla, que siempre tiene dos canales.
pub const RATE: u32 = 44_100;

#[derive(Default)]
#[repr(C)]
struct Layout {
    from: usize,
    count: usize,
    channels: u32,
    rate: u32,
    bits: u32,
    real: bool,
}

#[repr(C)]
struct Raw {
    samples: *const i16,
    count: usize,
    channels: u32,
    rate: u32,
    start: f64,
    volume: f32,
    rise: f32,
    fall: f32,
}

unsafe extern "C" {
    fn edilpir_sound_look(data: *const u8, size: usize, out: *mut Layout) -> u32;
    fn edilpir_sound_load(data: *const u8, size: usize, layout: *const Layout, out: *mut i16);
    fn edilpir_sound_mix(voices: *const Raw, count: usize, from: u64, pairs: usize, out: *mut [i16; 2]);
}

/// Un sonido suelto, con uno o dos canales.
#[derive(Clone, Debug, PartialEq)]
pub struct Clip {
    pub samples: Vec<i16>,
    pub channels: u32,
    pub rate: u32,
}

pub fn read_wav(data: &[u8]) -> Result<Clip, String> {
    let mut l = Layout::default();
    // SAFETY: solo se lee `data`.
    match unsafe { edilpir_sound_look(data.as_ptr(), data.len(), &mut l) } {
        0 => {}
        1 => return Err("no es un sonido WAV".into()),
        2 => return Err("el WAV está comprimido: guárdalo sin comprimir (PCM)".into()),
        _ => return Err("el WAV está vacío o dañado".into()),
    }
    let channels = l.channels.min(2);
    let mut samples = vec![0; l.count * channels as usize];
    // SAFETY: lo que dice `l` está comprobado con estos mismos datos, y cabe.
    unsafe { edilpir_sound_load(data.as_ptr(), data.len(), &l, samples.as_mut_ptr()) };
    Ok(Clip { samples, channels, rate: l.rate })
}

/// Lo que suena en una mezcla.
#[derive(Clone, Copy)]
pub struct Voice<'a> {
    pub samples: &'a [i16],
    pub channels: u32,
    pub rate: u32,
    /// Cuándo empieza, en segundos.
    pub start: f64,
    pub volume: f32,
    /// Lo que tarda en subir y en apagarse, en segundos.
    pub rise: f32,
    pub fall: f32,
}

/// Mezcla `pairs` instantes desde el `from`.
pub fn mix(voices: &[Voice], from: u64, pairs: usize) -> Vec<[i16; 2]> {
    let raw: Vec<Raw> = voices
        .iter()
        .filter(|v| (1..=2).contains(&v.channels) && v.rate > 0 && v.start.is_finite())
        .map(|v| Raw {
            samples: v.samples.as_ptr(),
            count: v.samples.len() / v.channels as usize,
            channels: v.channels,
            rate: v.rate,
            start: v.start,
            volume: v.volume,
            rise: v.rise,
            fall: v.fall,
        })
        .collect();
    let mut out = vec![[0; 2]; pairs];
    // SAFETY: cada voz tiene las muestras que dice, y `out` mide `pairs`.
    unsafe { edilpir_sound_mix(raw.as_ptr(), raw.len(), from, pairs, out.as_mut_ptr()) };
    out
}
