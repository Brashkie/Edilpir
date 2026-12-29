//! Dónde acaba una animación: una carpeta de imágenes, un GIF o un vídeo AVI.
//!
//! El GIF y el vídeo se escriben sobre la marcha en un archivo aparte, que toma su nombre al
//! terminar: si se cancela, no queda nada a medias ni se pierde el que hubiera.

use crate::{file_name, save_png};
use edilpir_kernels::files::{gif_frame, write_jpeg};
use edilpir_raster::Image;
use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{BufWriter, ErrorKind, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

/// Más deprisa, muchos programas enseñan un GIF a cámara lenta.
const GIF_FPS: u32 = 50;
const QUALITY: u32 = 92;
/// Los números de un AVI son de 32 bits.
const LARGEST: u64 = 0xF000_0000;

/// Lo que va antes de los datos del primer fotograma de un AVI, desde el principio.
const AVI_HEAD: usize = 224;

enum Kind {
    Pictures { folder: PathBuf, name: String },
    Gif { file: Draft, last: Vec<u32> },
    Avi { file: Draft, sizes: Vec<u32>, total: u64 },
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
    /// Según cómo acabe `path`: `.gif`, `.avi` o, si no, una carpeta nueva con ese nombre.
    pub fn new(path: &Path, size: (usize, usize), fps: u32) -> Result<Film, String> {
        let ends = |kind: &str| path.extension().is_some_and(|e| e.eq_ignore_ascii_case(kind));
        let kind = if ends("gif") {
            Kind::Gif { file: Draft::new(path)?, last: vec![0; size.0 * size.1] }
        } else if ends("avi") {
            let mut file = Draft::new(path)?;
            file.write(&[0; AVI_HEAD])?;
            Kind::Avi { file, sizes: Vec::new(), total: 0 }
        } else {
            let name = file_name(path);
            Kind::Pictures { folder: new_folder(path, &name)?, name }
        };
        Ok(Film { kind, size, fps: fps.max(1), count: 0 })
    }

    pub fn place(&self) -> &Path {
        match &self.kind {
            Kind::Pictures { folder, .. } => folder,
            Kind::Gif { file, .. } | Kind::Avi { file, .. } => &file.path,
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
            Kind::Avi { file, sizes, total } => {
                let mut data = write_jpeg(image.pixels(), self.size, QUALITY);
                *total += data.len() as u64 + 32;
                if *total > LARGEST {
                    return Err("el vídeo no cabe en un AVI: hazlo más corto o más pequeño".into());
                }
                sizes.push(data.len() as u32);
                data.resize(data.len().next_multiple_of(2), 0);
                file.write(b"00dc")?;
                file.write(&sizes[sizes.len() - 1].to_le_bytes())?;
                file.write(&data)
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
            Kind::Avi { file, sizes, .. } => {
                let mut index = Vec::from(*b"idx1");
                index.extend((sizes.len() as u32 * 16).to_le_bytes());
                let mut at = 4u32; // desde la marca «movi»
                for &size in sizes.iter() {
                    index.extend(b"00dc");
                    [0x10, at, size].iter().for_each(|v| index.extend(v.to_le_bytes()));
                    at += size.next_multiple_of(2) + 8;
                }
                file.write(&index)?;
                file.finish(&avi_head(sizes, self.size, self.fps, at))
            }
        }
    }
}

/// La cabecera de un AVI. `movie` es lo que ocupan los fotogramas con su marca.
fn avi_head(sizes: &[u32], (w, h): (usize, usize), fps: u32, movie: u32) -> Vec<u8> {
    let (w, h, count) = (w as u32, h as u32, sizes.len() as u32);
    let largest = sizes.iter().copied().max().unwrap_or(0);
    let mut out = Vec::with_capacity(AVI_HEAD);
    let mut put = |tag: &[u8], values: &[u32]| {
        out.extend(tag);
        values.iter().for_each(|v| out.extend(v.to_le_bytes()));
    };
    put(b"RIFF", &[AVI_HEAD as u32 - 12 + movie + 8 + count * 16]);
    put(b"AVI LIST", &[192]);
    // Microsegundos por fotograma, bytes por segundo, y que tiene índice.
    put(b"hdrlavih", &[56, 1_000_000 / fps, largest.saturating_mul(fps), 0, 0x10, count, 0, 1, largest, w, h, 0, 0, 0, 0]);
    put(b"LIST", &[116]);
    put(b"strlstrh", &[56]);
    put(b"vidsMJPG", &[0, 0, 0, 1, fps, 0, count, largest, 10_000, 0, 0, w | h << 16]);
    put(b"strf", &[40, 40, w, h, 1 | 24 << 16]);
    put(b"MJPG", &[w * h * 3, 0, 0, 0, 0]);
    put(b"LIST", &[movie]);
    put(b"movi", &[]);
    debug_assert_eq!(out.len(), AVI_HEAD);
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
        let mut film = Film::new(&path, (33, 20), 24).unwrap();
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

        let path = folder.join("b.gif");
        fs::write(&path, "lo de antes").unwrap();
        let mut film = Film::new(&path, (33, 20), 120).unwrap();
        assert_eq!(film.step(), 3);
        (0..3).for_each(|i| film.add(&image(i)).unwrap());
        drop(film);
        assert!(fs::read(&path).unwrap() == b"lo de antes" && files() == 2);
        let mut film = Film::new(&path, (33, 20), 24).unwrap();
        (0..3).for_each(|i| film.add(&image(i)).unwrap());
        film.finish().unwrap();
        let gif = fs::read(&path).unwrap();
        assert!(gif.starts_with(b"GIF89a") && gif.ends_with(&[0, b';']) && files() == 2);
        fs::remove_dir_all(&folder).unwrap();
    }
}
