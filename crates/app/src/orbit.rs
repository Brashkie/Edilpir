//! La cámara de la vista de trabajo. Las cuentas son del núcleo
//! (`crates/kernels/native/view.zig`).

use edilpir_kernels::view::{self, Lens};
use edilpir_math::Vec3;
use edilpir_raster::Camera;

/// Cámara que gira alrededor de un punto.
#[derive(Clone, Copy, Debug)]
pub struct Orbit(view::Orbit);

impl Orbit {
    /// Encuadra una caja, o un espacio pequeño si no hay ninguna.
    pub fn framing(bounds: Option<(Vec3, Vec3)>) -> Orbit {
        let (low, high) = bounds.unwrap_or((-Vec3::ONE, Vec3::ONE));
        Orbit(view::Orbit::new(low.to_array(), high.to_array()))
    }

    /// Mantiene la orientación y encuadra otra caja.
    pub fn focus(&mut self, bounds: Option<(Vec3, Vec3)>) {
        let (low, high) = bounds.unwrap_or((-Vec3::ONE, Vec3::ONE));
        self.0.frame(low.to_array(), high.to_array());
    }

    /// Gira según un arrastre en píxeles.
    pub fn rotate(&mut self, dx: f32, dy: f32) {
        self.0.rotate(dx, dy);
    }

    /// Desplaza el objetivo para que siga al cursor.
    pub fn pan(&mut self, dx: f32, dy: f32, view_height: f32) {
        self.0.pan(dx, dy, view_height);
    }

    pub fn zoom(&mut self, steps: f32) {
        self.0.zoom(steps);
    }

    /// Punto al que mira, distancia, giro e inclinación.
    pub fn values(&self) -> [f32; 6] {
        let (o, [x, y, z]) = (&self.0, self.0.target);
        [x, y, z, o.distance, o.yaw, o.pitch]
    }

    /// Se coloca según `values`.
    pub fn follow(&mut self, values: [f32; 6]) {
        self.0.follow(&values);
    }

    pub fn is_flat(&self) -> bool {
        self.0.lens != Lens::Perspective
    }

    /// Cambia entre perspectiva y ortográfica.
    pub fn toggle_flat(&mut self) {
        self.0.lens = if self.is_flat() { Lens::Perspective } else { Lens::Flat };
    }

    /// Ortográfica solo mientras no se gire.
    pub fn align(&mut self) {
        if !self.is_flat() {
            self.0.lens = Lens::Aligned;
        }
    }

    /// La misma, de frente a un eje y ortográfica.
    pub fn facing(mut self, (yaw, pitch): (f32, f32)) -> Orbit {
        let mut values = self.values();
        (values[4], values[5]) = (yaw, pitch);
        self.follow(values);
        self.0.lens = Lens::Flat;
        self
    }

    pub fn camera(&self) -> Camera {
        let c = self.0.camera();
        let [eye, right, up, forward] = [c.eye, c.right, c.up, c.forward].map(Vec3::from_array);
        Camera { eye, right, up, forward, tan_half_fov: c.tan_half_fov, near: c.near }
    }
}

/// La cámara con la forma que espera el núcleo.
pub(crate) fn native(c: &Camera) -> view::Camera {
    let [eye, right, up, forward] = [c.eye, c.right, c.up, c.forward].map(Vec3::to_array);
    view::Camera { eye, right, up, forward, tan_half_fov: c.tan_half_fov, near: c.near }
}

/// Posición en píxeles de un punto del mundo, o `None` si queda detrás.
pub fn project(camera: &Camera, p: Vec3, width: f32, height: f32) -> Option<(f32, f32)> {
    view::project(&native(camera), p.to_array(), [width, height]).map(Into::into)
}
