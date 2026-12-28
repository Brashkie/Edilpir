//! Imágenes para materiales. La lectura y la escritura están en el núcleo en Zig.

use edilpir_kernels::files::{self, Picture};
pub use edilpir_kernels::files::{encode_png, stored_png};
use std::borrow::Cow;
use std::sync::Arc;

/// Imagen de un material. Guarda también el archivo original para incluirlo en
/// el proyecto.
#[derive(Debug)]
pub struct Texture {
    pub name: String,
    /// Ancho, alto y píxeles de la imagen y de sus reducciones a la mitad, hasta 1x1.
    /// Los píxeles son bytes R, G, B y 255 en sRGB, con la fila superior primero.
    pub levels: Vec<(usize, usize, Vec<u32>)>,
    /// Color medio lineal.
    pub mean: [f32; 3],
    pub file: Vec<u8>,
    /// Los píxeles son normales calculadas a partir de las alturas de `file`.
    converted: bool,
}

impl Texture {
    /// Lee un PNG o un JPEG, según su contenido.
    pub fn new(name: &str, file: Vec<u8>) -> Result<Texture, String> {
        let picture = files::open_picture(&file)?;
        Ok(Texture::from_picture(name, picture, file, false))
    }

    fn from_picture(name: &str, picture: Picture, file: Vec<u8>, converted: bool) -> Texture {
        Texture { name: name.into(), levels: picture.levels, mean: picture.mean, file, converted }
    }

    /// La imagen como mapa de normales. Una en tonos de gris se entiende como
    /// alturas y se convierte; cualquier otra ya lo es.
    pub fn as_relief(self: Arc<Self>) -> Arc<Texture> {
        let (width, height, pixels) = &self.levels[0];
        let Some(map) = files::relief(*width, *height, pixels) else { return self };
        Arc::new(Texture::from_picture(&self.name, map, self.file.clone(), true))
    }

    /// Archivo con lo que se ve, y su extensión.
    pub fn picture(&self) -> (Cow<'_, [u8]>, &'static str) {
        if !self.converted {
            return (Cow::Borrowed(&self.file), self.kind());
        }
        let (w, h, pixels) = &self.levels[0];
        let rgb: Vec<u32> = pixels.iter().map(|p| p.swap_bytes() >> 8).collect();
        (Cow::Owned(encode_png(*w, *h, &rgb)), "png")
    }

    fn kind(&self) -> &'static str {
        if self.file.starts_with(&[0xFF, 0xD8]) { "jpg" } else { "png" }
    }

    /// Ancho y alto.
    pub fn size(&self) -> (usize, usize) {
        (self.levels[0].0, self.levels[0].1)
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// Lo que se comprime debe volver igual, sea liso, ruidoso o muy grande.
    #[test]
    fn written_images_read_back_the_same() {
        let mut seed = 1u32;
        let mut noise = || {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            seed >> 8
        };
        for (w, h, kind) in [(1, 1, 0), (3, 2, 0), (700, 300, 0), (640, 360, 1), (333, 77, 2), (257, 255, 3)] {
            let pixels: Vec<u32> = (0..w * h)
                .map(|i| match kind {
                    0 => 0x336699,
                    1 => (((i % w) as u32 * 255 / w as u32) << 16) | ((i / w) as u32 % 256),
                    2 => noise(),
                    _ => (noise() & 0x030303) + 0x202020 * ((i / 20) as u32 % 5),
                })
                .collect();
            let file = encode_png(w, h, &pixels);
            let texture = Texture::new("", file.clone()).unwrap();
            let (rw, rh, back) = texture.levels[0].clone();
            assert_eq!((rw, rh), (w, h));
            assert!(back.iter().zip(&pixels).all(|(b, p)| b.swap_bytes() >> 8 == *p), "{kind}");
            assert!(kind == 2 || w * h < 1000 || file.len() < w * h * 3 / 2, "{kind}: {}", file.len());
        }
    }

    /// 2x2: rojo, verde, azul y blanco.
    pub fn sample() -> Vec<u8> {
        let raw = [0, 255, 0, 0, 0, 255, 0, 0, 0, 0, 255, 255, 255, 255];
        stored_png(2, 2, &raw)
    }

    #[test]
    fn sizes_and_colors() {
        let t = Texture::new("", sample()).unwrap();
        assert_eq!((t.size(), t.levels.len(), t.mean), ((2, 2), 2, [0.5; 3]));
        assert_eq!(t.levels[0].2, [0xFF0000FF, 0xFF00FF00, 0xFFFF0000, 0xFFFFFFFF]);
        assert_eq!(t.levels[1], (1, 1, vec![0xFF808080]));
    }

    #[test]
    fn damage_never_panics() {
        let good = sample();
        for i in 0..good.len() {
            let mut bad = good.clone();
            bad[i] ^= 0x15;
            assert!(Texture::new("", bad).is_err(), "byte {i}");
            assert!(Texture::new("", good[..i].to_vec()).is_err());
        }
    }
}
