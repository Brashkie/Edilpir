//! Dibujo de las superficies: cuadros, ruido e imágenes.

use edilpir_kernels::shader::Node;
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

/// La imagen y sus reducciones, si las hay y están enteras. Solo vale mientras viva la imagen.
pub(crate) fn levels(look: Option<Look>) -> Vec<native::Level> {
    let Some(Look { paint: Paint::Image(levels), .. }) = look else { return Vec::new() };
    levels.iter().map_while(native::Level::new).collect()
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
    /// Nodos del material; sin ellos, solo el dibujo.
    pub nodes: &'a [Node],
}

impl Look<'_> {
    /// Versión para los núcleos. Solo vale mientras vivan la imagen y los nodos.
    pub(crate) fn kernel(&self) -> kernels::Look {
        let pattern = match self.paint {
            Paint::Checker => kernels::PATTERN_CHECKER,
            Paint::Noise => kernels::PATTERN_NOISE,
            _ => 0,
        };
        let image = levels(Some(*self)).first().copied();
        kernels::Look::new(pattern, self.color, self.second, self.scale, self.mapped, image, self.nodes)
    }
}
