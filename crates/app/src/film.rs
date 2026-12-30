//! Dónde acaba una animación: un vídeo MP4 o AVI, un GIF o una carpeta de imágenes.
//!
//! El GIF y los vídeos se escriben sobre la marcha en un archivo aparte, que toma su nombre al
//! terminar: si se cancela, no queda nada a medias ni se pierde el que hubiera.

use crate::{file_name, save_png};
use edilpir_kernels::files::{gif_frame, write_jpeg};
use edilpir_kernels::pack::Pack;
use edilpir_kernels::sound::RATE;
use edilpir_raster::Image;
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{BufWriter, ErrorKind, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

/// Más deprisa, muchos programas enseñan un GIF a cámara lenta.
const GIF_FPS: u32 = 50;
const QUALITY: u32 = 92;
/// Con esto no se distingue del original a simple vista.
const MP4_LEVEL: u32 = 18;
/// Los números de un AVI son de 32 bits.
const LARGEST: u64 = 0xF000_0000;

/// Lo que va antes de los datos del primer fotograma de un AVI, desde el principio.
const AVI_HEAD: usize = 224;
/// Lo que añade a la cabecera el sonido.
const SOUND_HEAD: usize = 100;

enum Kind {
    Pictures { folder: PathBuf, name: String },
    Gif { file: Draft, last: Vec<u32> },
    Mp4 { file: Draft, pack: Pack },
    Avi { file: Draft, sizes: Vec<u32>, total: u64, sound: Vec<[i16; 2]> },
}

pub struct Film {
    kind: Kind,
    size: (usize, usize),
    fps: u32,
    count: u32,
}

/// Archivo a medio escribir. Si no se termina, se borra.
struct Draft {
    file: Option<BufWriter<File>>,
    draft: PathBuf,
    path: PathBuf,
}

impl Draft {
    fn new(path: &Path) -> Result<Draft, String> {
        let mut name = OsString::from(path.file_name().ok_or("falta el nombre del archivo")?);
        name.push(".parte");
        let draft = path.with_file_name(name);
        let file = File::create(&draft).map_err(|e| format!("{}: {e}", draft.display()))?;
        Ok(Draft { file: Some(BufWriter::new(file)), draft, path: path.into() })
    }

    fn write(&mut self, data: &[u8]) -> Result<(), String> {
        let Some(file) = &mut self.file else { return Ok(()) };
        file.write_all(data).map_err(|e| format!("{}: {e}", self.path.display()))
    }

    /// Escribe `head` al principio, si no está vacío, y le pone su nombre.
    fn finish(&mut self, head: &[u8]) -> Result<(), String> {
        let Some(mut file) = self.file.take() else { return Ok(()) };
        let done = (|| {
            if !head.is_empty() {
                file.seek(SeekFrom::Start(0))?;
                file.write_all(head)?;
            }
            file.flush()?;
            drop(file);
            fs::rename(&self.draft, &self.path)
        })();
        done.map_err(|e| {
            let _ = fs::remove_file(&self.draft);
            format!("{}: {e}", self.path.display())
        })
    }
}

impl Drop for Draft {
    fn drop(&mut self) {
        if self.file.take().is_some() {
            let _ = fs::remove_file(&self.draft);
        }
    }
}

impl Film {
    /// Según cómo acabe `path`: `.mp4`, `.avi`, `.gif` o, si no, una carpeta nueva con ese nombre.
    /// `sound` es la mezcla entera, a `RATE`, o nada.
    pub fn new(path: &Path, size: (usize, usize), fps: u32, sound: Vec<[i16; 2]>) -> Result<Film, String> {
        let ends = |kind: &str| path.extension().is_some_and(|e| e.eq_ignore_ascii_case(kind));
        let fps = fps.max(1);
        let kind = if ends("mp4") || ends("m4v") || ends("mov") {
            let pack = Pack::new(size, fps, MP4_LEVEL, sound)?;
            Kind::Mp4 { file: Draft::new(path)?, pack }
        } else if ends("gif") {
            Kind::Gif { file: Draft::new(path)?, last: vec![0; size.0 * size.1] }
        } else if ends("avi") {
            let mut file = Draft::new(path)?;
            file.write(&vec![0; AVI_HEAD + if sound.is_empty() { 0 } else { SOUND_HEAD }])?;
            Kind::Avi { file, sizes: Vec::new(), total: 0, sound }
        } else {
            let name = file_name(path);
            let folder = new_folder(path, &name)?;
            if !sound.is_empty() {
                let path = folder.join(format!("{name}.wav"));
                fs::write(&path, wav(&sound)).map_err(|e| format!("{}: {e}", path.display()))?;
            }
            Kind::Pictures { folder, name }
        };
        Ok(Film { kind, size, fps, count: 0 })
    }

    pub fn place(&self) -> &Path {
        match &self.kind {
            Kind::Pictures { folder, .. } => folder,
            Kind::Gif { file, .. } | Kind::Mp4 { file, .. } | Kind::Avi { file, .. } => &file.path,
        }
    }

    /// Si lo que va escribiendo solo vale entero.
    pub fn is_whole(&self) -> bool {
        !matches!(self.kind, Kind::Pictures { .. })
    }

    /// De cuántos en cuántos fotogramas de la animación va.
    pub fn step(&self) -> u32 {
        if matches!(self.kind, Kind::Gif { .. }) { self.fps.div_ceil(GIF_FPS) } else { 1 }
    }

    pub fn add(&mut self, image: &Image) -> Result<(), String> {
        assert_eq!((image.width(), image.height()), self.size);
        let (step, i) = (self.step(), self.count);
        self.count += 1;
        match &mut self.kind {
            Kind::Pictures { folder, name } => save_png(&folder.join(format!("{name}_{i:04}.png")), image),
            Kind::Gif { file, last } => {
                // En centésimas, sin que el redondeo se vaya acumulando.
                let at = |i: u32| (u64::from(i * step) * 100 + u64::from(self.fps) / 2) / u64::from(self.fps);
                let delay = (at(i + 1) - at(i)).min(u16::MAX.into()) as u16;
                file.write(&gif_frame(image.pixels(), last, self.size, i == 0, delay))
            }
            Kind::Mp4 { file, pack } => file.write(pack.add(image.pixels())?),
            Kind::Avi { file, sizes, total, sound } => {
                let mut data = write_jpeg(image.pixels(), self.size, QUALITY);
                let part = share(sound, self.fps, i);
                *total += (data.len() + size_of_val(part)) as u64 + 64;
                if *total > LARGEST {
                    return Err("el vídeo no cabe en un AVI: hazlo más corto o más pequeño".into());
                }
                sizes.push(data.len() as u32);
                data.resize(data.len().next_multiple_of(2), 0);
                file.write(b"00dc")?;
                file.write(&sizes[sizes.len() - 1].to_le_bytes())?;
                file.write(&data)?;
                if sound.is_empty() {
                    return Ok(());
                }
                // El sonido de cada fotograma va justo detrás.
                file.write(b"01wb")?;
                file.write(&(size_of_val(part) as u32).to_le_bytes())?;
                file.write(&bytes(part))
            }
        }
    }

    pub fn finish(&mut self) -> Result<(), String> {
        match &mut self.kind {
            Kind::Pictures { .. } => Ok(()),
            Kind::Gif { file, .. } => {
                file.write(b";")?;
                file.finish(&[])
            }
            Kind::Mp4 { file, pack } => {
                let (last, first) = pack.finish();
                file.write(last)?;
                file.finish(first)
            }
            Kind::Avi { file, sizes, sound, .. } => {
                let mut index = Vec::from(*b"idx1");
                let entries = sizes.len() as u32 * if sound.is_empty() { 1 } else { 2 };
                index.extend((entries * 16).to_le_bytes());
                let mut at = 4u32; // desde la marca «movi»
                let mut put = |tag: &[u8], size: u32| {
                    index.extend(tag);
                    [0x10, at, size].iter().for_each(|v| index.extend(v.to_le_bytes()));
                    at += size.next_multiple_of(2) + 8;
                };
                let mut heard = 0;
                for (&size, i) in sizes.iter().zip(0..) {
                    put(b"00dc", size);
                    if !sound.is_empty() {
                        let part = share(sound, self.fps, i);
                        heard += part.len() as u32;
                        put(b"01wb", size_of_val(part) as u32);
                    }
                }
                file.write(&index)?;
                file.finish(&avi_head(sizes, self.size, self.fps, at, heard))
            }
        }
    }
}

/// La parte del sonido que le toca al fotograma `i`.
fn share(sound: &[[i16; 2]], fps: u32, i: u32) -> &[[i16; 2]] {
    let at = |i: u32| ((u64::from(i) * u64::from(RATE) / u64::from(fps)) as usize).min(sound.len());
    &sound[at(i)..at(i + 1)]
}

fn bytes(sound: &[[i16; 2]]) -> Vec<u8> {
    sound.iter().flatten().flat_map(|s| s.to_le_bytes()).collect()
}

/// Un archivo WAV con la mezcla.
fn wav(sound: &[[i16; 2]]) -> Vec<u8> {
    let size = size_of_val(sound) as u32;
    let mut out = Vec::with_capacity(44 + size as usize);
    let mut put = |tag: &[u8], values: &[u32]| {
        out.extend(tag);
        values.iter().for_each(|v| out.extend(v.to_le_bytes()));
    };
    put(b"RIFF", &[36 + size]);
    put(b"WAVEfmt ", &[16, 1 | 2 << 16, RATE, RATE * 4, 4 | 16 << 16]);
    put(b"data", &[size]);
    out.extend(bytes(sound));
    out
}

/// La cabecera de un AVI. `movie` es lo que ocupan los fotogramas con su marca, y `heard`,
/// los instantes de sonido, si tiene.
fn avi_head(sizes: &[u32], (w, h): (usize, usize), fps: u32, movie: u32, heard: u32) -> Vec<u8> {
    let (extra, streams) = if heard > 0 { (SOUND_HEAD as u32, 2) } else { (0, 1) };
    let (w, h, count) = (w as u32, h as u32, sizes.len() as u32);
    let largest = sizes.iter().copied().max().unwrap_or(0);
    let mut out = Vec::with_capacity(AVI_HEAD);
    let mut put = |tag: &[u8], values: &[u32]| {
        out.extend(tag);
        values.iter().for_each(|v| out.extend(v.to_le_bytes()));
    };
    put(b"RIFF", &[AVI_HEAD as u32 + extra - 12 + movie + 8 + count * 16 * streams]);
    put(b"AVI LIST", &[192 + extra]);
    // Microsegundos por fotograma, bytes por segundo, y que tiene índice.
    put(b"hdrlavih", &[56, 1_000_000 / fps, largest.saturating_mul(fps), 0, 0x10, count, 0, streams, largest, w, h, 0, 0, 0, 0]);
    put(b"LIST", &[116]);
    put(b"strlstrh", &[56]);
    put(b"vidsMJPG", &[0, 0, 0, 1, fps, 0, count, largest, 10_000, 0, 0, w | h << 16]);
    put(b"strf", &[40, 40, w, h, 1 | 24 << 16]);
    put(b"MJPG", &[w * h * 3, 0, 0, 0, 0]);
    if heard > 0 {
        put(b"LIST", &[92]);
        put(b"strlstrh", &[56]);
        put(b"auds", &[0, 0, 0, 0, 1, RATE, 0, heard, RATE * 4 / fps + 4, u32::MAX, 4, 0, 0]);
        put(b"strf", &[16, 1 | 2 << 16, RATE, RATE * 4, 4 | 16 << 16]);
    }
    put(b"LIST", &[movie]);
    put(b"movi", &[]);
    debug_assert_eq!(out.len(), AVI_HEAD + extra as usize);
    out
}

/// Carpeta nueva junto a `path`: nunca se escribe donde ya hay algo.
fn new_folder(path: &Path, name: &str) -> Result<PathBuf, String> {
    let mut names = std::iter::once(name.to_owned()).chain((2..1000).map(|n| format!("{name} {n}")));
    loop {
        let folder = path.with_file_name(names.next().ok_or("Ya hay demasiadas carpetas con ese nombre")?);
        match fs::create_dir(&folder) {
            Ok(()) => return Ok(folder),
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
            Err(e) => return Err(format!("{}: {e}", folder.display())),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn image(at: usize) -> Image {
        let mut image = Image::new(33, 20);
        image.pixels_mut().iter_mut().enumerate().for_each(|(i, p)| *p = if i % 33 == at { 0xFFFFFF } else { 0x204060 });
        image
    }

    #[test]
    fn films_are_complete_or_nothing() {
        let folder = std::env::temp_dir().join(format!("edilpir-film-{}", std::process::id()));
        fs::create_dir_all(&folder).unwrap();
        let files = || fs::read_dir(&folder).unwrap().count();
        let word = |data: &[u8], at: usize| u32::from_le_bytes(data[at..at + 4].try_into().unwrap()) as usize;

        let path = folder.join("a.avi");
        let mut film = Film::new(&path, (33, 20), 24, Vec::new()).unwrap();
        (0..3).for_each(|i| film.add(&image(i)).unwrap());
        assert!(!path.exists() && files() == 1);
        film.finish().unwrap();
        let avi = fs::read(&path).unwrap();
        // Cada trozo mide lo que dice, y el índice lleva a los fotogramas.
        assert_eq!(word(&avi, 4) + 8, avi.len());
        let movie = AVI_HEAD - 4;
        assert_eq!((&avi[movie..movie + 4], word(&avi, 16) + 20), (&b"movi"[..], movie - 8));
        let index = movie + word(&avi, movie - 4);
        assert_eq!((&avi[index..index + 4], word(&avi, index + 4)), (&b"idx1"[..], 48));
        for i in 0..3 {
            let entry = index + 8 + i * 16;
            let (at, size) = (movie + word(&avi, entry + 8), word(&avi, entry + 12));
            assert_eq!((&avi[at..at + 4], word(&avi, at + 4)), (&b"00dc"[..], size));
            assert_eq!((&avi[at + 8..at + 10], &avi[at + 6 + size..at + 8 + size]), (&[0xFF, 0xD8][..], &[0xFF, 0xD9][..]));
        }

        // Con sonido, cada fotograma lleva detrás el suyo, y entre todos lo llevan entero.
        let sound: Vec<[i16; 2]> = (0..(RATE / 8) as i16).map(|i| [i, -i]).collect();
        let mut film = Film::new(&path, (33, 20), 24, sound.clone()).unwrap();
        (0..3).for_each(|i| film.add(&image(i)).unwrap());
        film.finish().unwrap();
        let avi = fs::read(&path).unwrap();
        assert_eq!(word(&avi, 4) + 8, avi.len());
        let movie = AVI_HEAD + SOUND_HEAD - 4;
        assert_eq!((&avi[movie..movie + 4], word(&avi, 16) + 20), (&b"movi"[..], movie - 8));
        let index = movie + word(&avi, movie - 4);
        assert_eq!((&avi[index..index + 4], word(&avi, index + 4)), (&b"idx1"[..], 96));
        let mut heard = Vec::<u8>::new();
        for i in 0..6 {
            let entry = index + 8 + i * 16;
            let (at, size) = (movie + word(&avi, entry + 8), word(&avi, entry + 12));
            assert_eq!((&avi[at..at + 4], word(&avi, at + 4)), (&[b"00dc", b"01wb"][i % 2][..], size));
            if i % 2 == 1 {
                heard.extend(&avi[at + 8..at + 8 + size]);
            }
        }
        assert!(heard == bytes(&sound));
        let clip = edilpir_kernels::sound::read(&wav(&sound)).unwrap();
        assert_eq!((clip.channels, clip.rate, &clip.samples[..]), (2, RATE, sound.as_flattened()));

        // El MP4 se abre como cualquier otro, con su sonido.
        let path = folder.join("a.mp4");
        let mut film = Film::new(&path, (33, 20), 24, sound).unwrap();
        (0..3).for_each(|i| film.add(&image(i)).unwrap());
        assert!(!path.exists());
        film.finish().unwrap();
        let mp4 = fs::read(&path).unwrap();
        fs::remove_file(&path).unwrap();
        let clip = edilpir_kernels::sound::read(&mp4).unwrap();
        assert_eq!((clip.channels, clip.rate), (2, RATE));
        assert!((RATE as usize / 8..RATE as usize / 8 + 2).contains(&(clip.samples.len() / 2)));
        assert!(Film::new(&path, (5000, 20), 24, Vec::new()).is_err() && files() == 1);

        let path = folder.join("b.gif");
        fs::write(&path, "lo de antes").unwrap();
        let mut film = Film::new(&path, (33, 20), 120, Vec::new()).unwrap();
        assert_eq!(film.step(), 3);
        (0..3).for_each(|i| film.add(&image(i)).unwrap());
        drop(film);
        assert!(fs::read(&path).unwrap() == b"lo de antes" && files() == 2);
        let mut film = Film::new(&path, (33, 20), 24, Vec::new()).unwrap();
        (0..3).for_each(|i| film.add(&image(i)).unwrap());
        film.finish().unwrap();
        let gif = fs::read(&path).unwrap();
        assert!(gif.starts_with(b"GIF89a") && gif.ends_with(&[0, b';']) && files() == 2);
        fs::remove_dir_all(&folder).unwrap();
    }
}
