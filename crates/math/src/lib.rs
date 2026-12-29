//! Tipos matemáticos básicos. Sistema diestro, eje Y hacia arriba.
//!
//! Aquí solo están las operaciones de una línea, que se incrustan donde se usan;
//! lo demás lo calcula el núcleo en Zig (`native/math.zig`).

use edilpir_kernels::geometry as native;
use std::ops::{Add, AddAssign, Mul, Neg, Sub};

#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(C)]
pub struct Vec3 {
    pub x: f32,
    pub y: f32,
    pub z: f32,
}

pub const fn vec3(x: f32, y: f32, z: f32) -> Vec3 {
    Vec3 { x, y, z }
}

impl Vec3 {
    pub const ONE: Vec3 = vec3(1.0, 1.0, 1.0);
    pub const ZERO: Vec3 = vec3(0.0, 0.0, 0.0);
    pub const Y: Vec3 = vec3(0.0, 1.0, 0.0);

    #[inline]
    pub fn dot(self, o: Vec3) -> f32 {
        self.x * o.x + self.y * o.y + self.z * o.z
    }

    #[inline]
    pub fn cross(self, o: Vec3) -> Vec3 {
        vec3(
            self.y * o.z - self.z * o.y,
            self.z * o.x - self.x * o.z,
            self.x * o.y - self.y * o.x,
        )
    }

    #[inline]
    pub fn length(self) -> f32 {
        self.dot(self).sqrt()
    }

    /// Devuelve el vector nulo si la longitud no es normalizable.
    #[inline]
    pub fn normalized(self) -> Vec3 {
        let len = self.length();
        if len > 0.0 && len.is_finite() { self * (1.0 / len) } else { Vec3::ZERO }
    }

    pub fn min(self, o: Vec3) -> Vec3 {
        vec3(self.x.min(o.x), self.y.min(o.y), self.z.min(o.z))
    }

    pub fn max(self, o: Vec3) -> Vec3 {
        vec3(self.x.max(o.x), self.y.max(o.y), self.z.max(o.z))
    }

    /// Giro alrededor de un eje unitario, en radianes.
    pub fn rotated(self, axis: Vec3, angle: f32) -> Vec3 {
        let (s, c) = angle.sin_cos();
        self * c + axis.cross(self) * s + axis * (axis.dot(self) * (1.0 - c))
    }

    pub fn to_array(self) -> [f32; 3] {
        [self.x, self.y, self.z]
    }

    pub fn from_array([x, y, z]: [f32; 3]) -> Vec3 {
        vec3(x, y, z)
    }

    /// La misma lista, vista como la usa el núcleo.
    pub fn arrays(points: &[Vec3]) -> &[[f32; 3]] {
        // SAFETY: `Vec3` es `repr(C)` con tres `f32`, igual que `[f32; 3]`.
        unsafe { std::slice::from_raw_parts(points.as_ptr().cast(), points.len()) }
    }

    pub fn arrays_mut(points: &mut [Vec3]) -> &mut [[f32; 3]] {
        // SAFETY: como en `arrays`.
        unsafe { std::slice::from_raw_parts_mut(points.as_mut_ptr().cast(), points.len()) }
    }

    /// Copia de una lista del núcleo.
    pub fn list(points: &[[f32; 3]]) -> Vec<Vec3> {
        // SAFETY: como en `arrays`.
        unsafe { std::slice::from_raw_parts(points.as_ptr().cast::<Vec3>(), points.len()) }.to_vec()
    }

    pub fn is_finite(self) -> bool {
        self.x.is_finite() && self.y.is_finite() && self.z.is_finite()
    }
}

impl Add for Vec3 {
    type Output = Vec3;
    #[inline]
    fn add(self, o: Vec3) -> Vec3 {
        vec3(self.x + o.x, self.y + o.y, self.z + o.z)
    }
}

impl AddAssign for Vec3 {
    fn add_assign(&mut self, o: Vec3) {
        *self = *self + o;
    }
}

impl Sub for Vec3 {
    type Output = Vec3;
    #[inline]
    fn sub(self, o: Vec3) -> Vec3 {
        vec3(self.x - o.x, self.y - o.y, self.z - o.z)
    }
}

impl Mul<f32> for Vec3 {
    type Output = Vec3;
    #[inline]
    fn mul(self, s: f32) -> Vec3 {
        vec3(self.x * s, self.y * s, self.z * s)
    }
}

impl Neg for Vec3 {
    type Output = Vec3;
    #[inline]
    fn neg(self) -> Vec3 {
        self * -1.0
    }
}

/// Transformación afín guardada por columnas; `t` es la traslación.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Affine {
    pub x: Vec3,
    pub y: Vec3,
    pub z: Vec3,
    pub t: Vec3,
}

/// Los ángulos de Euler del mismo giro que quedan más cerca de `last`, para que
/// al pasar de unos a otros no se den vueltas de más.
pub fn nearest_turn(turn: Vec3, last: Vec3) -> Vec3 {
    Vec3::from_array(native::nearest_turn(turn.to_array(), last.to_array()))
}

impl Affine {
    pub const IDENTITY: Affine =
        Affine { x: vec3(1.0, 0.0, 0.0), y: Vec3::Y, z: vec3(0.0, 0.0, 1.0), t: Vec3::ZERO };

    /// Ángulos en radianes; gira primero en X, luego en Y y luego en Z.
    pub fn rotation(angles: Vec3) -> Affine {
        Affine::from_columns(native::rotation(angles.to_array()))
    }

    /// Los tres ejes y la traslación.
    pub fn columns(&self) -> native::Columns {
        [self.x, self.y, self.z, self.t].map(Vec3::to_array)
    }

    fn from_columns(columns: native::Columns) -> Affine {
        let [x, y, z, t] = columns.map(Vec3::from_array);
        Affine { x, y, z, t }
    }

    /// Inversa de `rotation`. Supone que la parte lineal es una rotación.
    pub fn euler(&self) -> Vec3 {
        Vec3::from_array(native::euler(&self.columns()))
    }

    #[inline]
    pub fn point(&self, p: Vec3) -> Vec3 {
        self.vector(p) + self.t
    }

    /// Como `point`, para una dirección o un desplazamiento.
    #[inline]
    pub fn vector(&self, v: Vec3) -> Vec3 {
        self.x * v.x + self.y * v.y + self.z * v.z
    }

    pub fn determinant(&self) -> f32 {
        self.x.dot(self.y.cross(self.z))
    }

    pub fn inverse(&self) -> Option<Affine> {
        native::inverse(&self.columns()).map(Affine::from_columns)
    }
}

/// Primero `o` y luego `self`.
impl Mul for Affine {
    type Output = Affine;
    fn mul(self, o: Affine) -> Affine {
        Affine { x: self.vector(o.x), y: self.vector(o.y), z: self.vector(o.z), t: self.point(o.t) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn euler_round_trip() {
        for angles in [vec3(0.3, -0.8, 2.5), vec3(-3.0, 1.2, 0.0), vec3(0.4, std::f32::consts::FRAC_PI_2, 0.9)] {
            let a = Affine::rotation(angles);
            let b = Affine::rotation(a.euler());
            for (p, q) in [(a.x, b.x), (a.y, b.y), (a.z, b.z)] {
                assert!((p - q).length() < 1e-3, "{angles:?}");
            }
        }
    }

    #[test]
    fn inverse_undoes_transform() {
        let mut m = Affine::rotation(vec3(0.3, 1.0, -2.0));
        (m.x, m.y, m.z, m.t) = (m.x * 2.0, m.y * -0.5, m.z * 3.0, vec3(4.0, 5.0, -6.0));
        let p = vec3(1.0, 2.0, 3.0);
        assert!((m.inverse().unwrap().point(m.point(p)) - p).length() < 1e-4);
        m.x = Vec3::ZERO;
        assert!(m.inverse().is_none());
    }

    #[test]
    fn cross_is_right_handed() {
        assert_eq!(vec3(1.0, 0.0, 0.0).cross(Vec3::Y), vec3(0.0, 0.0, 1.0));
    }

    #[test]
    fn normalizing_zero_is_safe() {
        assert_eq!(Vec3::ZERO.normalized(), Vec3::ZERO);
    }
}
