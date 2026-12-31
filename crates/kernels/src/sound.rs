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
    fn edilpir_sound_read(data: *const u8, size: usize, most: usize, out: *mut Layout, samples: *mut *mut i16) -> u32;
    fn edilpir_sound_free(samples: *mut i16, count: usize);
    fn edilpir_sound_mix(voices: *const Raw, count: usize, from: u64, pairs: usize, out: *mut [i16; 2]);
}

/// Un sonido suelto, con uno o dos canales.
#[derive(Clone, Debug, PartialEq)]
pub struct Clip {
    pub samples: Vec<i16>,
    pub channels: u32,
    pub rate: u32,
}

/// Diez minutos en estéreo.
pub const LONGEST: usize = 60 * 10 * 48_000 * 2;

/// Lee un WAV, un MP3, un FLAC, un OGG o el sonido de un vídeo o un `.m4a`.
pub fn read(data: &[u8]) -> Result<Clip, String> {
    let mut l = Layout::default();
    let mut found = std::ptr::null_mut();
    // SAFETY: solo se lee `data`.
    match unsafe { edilpir_sound_read(data.as_ptr(), data.len(), LONGEST, &mut l, &mut found) } {
        0 => {}
        1 => return Err("no es un sonido WAV, MP3, FLAC, M4A, OGG ni OPUS".into()),
        4 => return Err("el sonido es demasiado largo: como mucho, diez minutos".into()),
        2 => return Err("el WAV está comprimido: guárdalo sin comprimir (PCM)".into()),
        _ => return Err("el sonido está vacío o dañado".into()),
    }
    let count = l.count * l.channels as usize;
    // SAFETY: si ha ido bien, son `count` muestras, que se copian antes de soltarlas.
    let samples = unsafe {
        let samples = std::slice::from_raw_parts(found, count).to_vec();
        edilpir_sound_free(found, count);
        samples
    };
    Ok(Clip { samples, channels: l.channels, rate: l.rate })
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
