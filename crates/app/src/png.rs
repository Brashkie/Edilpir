use edilpir_raster::Image;
use edilpir_scene::encode_png;

/// La imagen como PNG RGB.
pub fn to_png(image: &Image) -> Vec<u8> {
    encode_png(image.width(), image.height(), image.pixels())
}
