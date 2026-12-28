//! Dibujo de las superficies: cuadros, ruido e imágenes.

use edilpir_kernels::{self as kernels, raster as native};

/// Ancho, alto y píxeles, con bytes R, G, B y uno libre en sRGB.
pub type Picture = (usize, usize, Vec<u32>);

#[derive(Clone, Copy, Debug)]
pub enum Paint<'a> {
    Plain,
    Checker,
    Noise,
    /// La imagen y sus reducciones, cada una de la mitad de tamaño.
    Image(&'a [Picture]),
}

impl Paint<'_> {
    pub(crate) fn code(&self) -> u32 {
        match self {
            Paint::Plain => native::PAINT_PLAIN,
            Paint::Checker => native::PAINT_CHECKER,
            Paint::Noise => native::PAINT_NOISE,
            Paint::Image(_) => native::PAINT_IMAGE,
        }
    }
}

/// La imagen y sus reducciones, si las hay. Solo vale mientras viva la imagen.
pub(crate) fn levels(look: Option<Look>) -> Vec<native::Level> {
    let Some(Look { paint: Paint::Image(levels), .. }) = look else { return Vec::new() };
    let level = |(width, height, pixels): &Picture| {
        let whole = width.checked_mul(*height) == Some(pixels.len());
        let [width, height] = if whole { [*width as u32, *height as u32] } else { [0; 2] };
        native::Level { texels: pixels.as_ptr(), width, height }
    };
    levels.iter().map(level).collect()
}

#[derive(Clone, Copy, Debug)]
pub struct Look<'a> {
    pub paint: Paint<'a>,
    /// Colores lineales; el segundo es el de los cuadros y el ruido.
    pub color: [f32; 3],
    pub second: [f32; 3],
    /// Repeticiones del dibujo por unidad.
    pub scale: f32,
    /// Coloca el dibujo según las UV de la malla; si no, según su forma.
    pub mapped: bool,
    pub average: [f32; 3],
}

impl Look<'_> {
    /// Versión para los núcleos con la imagen reducida `level` veces. Solo vale
    /// mientras viva la imagen.
    pub fn kernel(&self, level: usize) -> kernels::Look {
        let mut look = kernels::Look {
            texels: std::ptr::null(),
            color: self.color,
            pattern: match self.paint {
                Paint::Checker => kernels::PATTERN_CHECKER,
                Paint::Noise => kernels::PATTERN_NOISE,
                _ => 0,
            },
            second: self.second,
            scale: self.scale,
            width: 0,
            height: 0,
            mapped: self.mapped as u32,
        };
        if let Paint::Image(levels @ [.., last]) = self.paint {
            let (width, height, pixels) = levels.get(level).unwrap_or(last);
            if width * height > 0 && pixels.len() == width * height {
                look.texels = pixels.as_ptr();
                (look.width, look.height) = (*width as u32, *height as u32);
                look.pattern = kernels::PATTERN_IMAGE;
            }
        }
        look
    }
}
