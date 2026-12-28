use crate::Mesh;
use edilpir_kernels::geometry::{self as native, CONE, CUBE, CYLINDER, Input, Op, PLANE, SPHERE, TORUS};

fn shape(kind: u32, [x, y]: [f32; 2], [major, minor]: [u32; 2]) -> Mesh {
    let input = Input {
        op: Op::Primitive,
        counts: [kind, major, minor, 0, 0],
        numbers: [x, y, 0.0, 0.0],
        ..Default::default()
    };
    Mesh::from_native(&native::run(&input).expect("las primitivas usan tamaños y divisiones razonables"))
}

/// Cubo centrado en el origen, con caras orientadas hacia fuera.
pub fn cube(size: f32) -> Mesh {
    shape(CUBE, [size, 0.0], [0; 2])
}

/// Toro alrededor del eje Y, con `major_segments * minor_segments` cuadrados.
pub fn torus(major: f32, minor: f32, major_segments: u32, minor_segments: u32) -> Mesh {
    shape(TORUS, [major, minor], [major_segments, minor_segments])
}

/// Cuadrado horizontal de lado `size` que mira hacia arriba.
pub fn plane(size: f32) -> Mesh {
    shape(PLANE, [size, 0.0], [0; 2])
}

/// Esfera de paralelos y meridianos.
pub fn sphere(radius: f32, segments: u32, rings: u32) -> Mesh {
    shape(SPHERE, [radius, 0.0], [segments, rings])
}

pub fn cylinder(radius: f32, height: f32, segments: u32) -> Mesh {
    shape(CYLINDER, [radius, height], [segments, 0])
}

pub fn cone(radius: f32, height: f32, segments: u32) -> Mesh {
    shape(CONE, [radius, height], [segments, 0])
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::edit::tests::{assert_closed, volume};
    use crate::EditMesh;

    #[test]
    fn primitives_are_closed_and_have_the_right_volume() {
        let pi = std::f32::consts::PI;
        for (mesh, expected) in [
            (cube(2.0), 8.0),
            (torus(1.0, 0.4, 200, 100), 2.0 * pi * pi * 0.16),
            (sphere(1.0, 128, 64), 4.0 / 3.0 * pi),
            (cylinder(1.0, 2.0, 128), 2.0 * pi),
            (cone(1.0, 3.0, 128), pi),
        ] {
            // Positivo solo si las caras miran hacia fuera.
            assert!((volume(&mesh) - expected).abs() < 0.02);
            assert_closed(&EditMesh::from(&mesh));
        }
    }
}
