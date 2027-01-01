use crate::Mesh;
use edilpir_kernels::geometry::{self as native, CAPSULE, CONE, CUBE, CYLINDER, GEAR, Input, Op, PLANE, SPHERE, SPRING, STAIRS, TERRAIN, TORUS, TUBE};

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

/// Cilindro acabado en medias esferas; `height` es lo que mide entera.
pub fn capsule(radius: f32, height: f32, segments: u32, rings: u32) -> Mesh {
    shape(CAPSULE, [radius, height], [segments, rings])
}

/// Cilindro hueco, con la pared de un cuarto del radio.
pub fn tube(radius: f32, height: f32, segments: u32) -> Mesh {
    shape(TUBE, [radius, height], [segments, 0])
}

pub fn spring(radius: f32, height: f32, turns: u32) -> Mesh {
    shape(SPRING, [radius, height], [turns, 0])
}

/// Rueda dentada con un agujero en medio.
pub fn gear(radius: f32, thickness: f32, teeth: u32) -> Mesh {
    shape(GEAR, [radius, thickness], [teeth, 0])
}

/// Escalera maciza dentro de un cubo de lado `size`.
pub fn stairs(size: f32, steps: u32) -> Mesh {
    shape(STAIRS, [size, 0.0], [steps, 0])
}

/// Una isla con montes, hasta unos `height` de alto.
pub fn terrain(size: f32, height: f32, divisions: u32) -> Mesh {
    shape(TERRAIN, [size, height], [divisions, 0])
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
            (capsule(0.5, 2.0, 128, 32), pi * (0.25 + 0.125 * 4.0 / 3.0)),
            (tube(1.0, 2.0, 128), 2.0 * pi * (1.0 - 0.75 * 0.75)),
            // Un alambre de radio 0,08 que da tres vueltas.
            (spring(0.5, 1.0, 3), pi * 0.0064 * (6.0 * pi * 0.42f32).hypot(0.84)),
            (stairs(1.0, 10), 0.55),
        ] {
            // Positivo solo si las caras miran hacia fuera.
            assert!((volume(&mesh) - expected).abs() < 0.02);
            assert_closed(&EditMesh::from(&mesh));
        }
        for teeth in [0, 3, 5, 12, 60] {
            let mesh = gear(1.0, 0.5, teeth);
            let size = volume(&mesh);
            assert!(size > 0.5 && size < pi * 0.5, "{teeth}: {size}");
            assert_closed(&EditMesh::from(&mesh));
        }
    }

    #[test]
    fn a_terrain_is_a_hill_over_the_ground_with_flat_borders() {
        let mesh = terrain(4.0, 1.0, 64);
        assert_eq!(mesh.face_count(), 64 * 64);
        let (low, high) = mesh.bounds().unwrap();
        assert!(low.y == 0.0 && high.y > 0.4 && high.y < 1.2, "{low:?} {high:?}");
        assert!(mesh.positions().iter().all(|p| p.x.abs() < 2.0 && p.z.abs() < 2.0 || p.y == 0.0));
        let edit = EditMesh::from(&mesh);
        assert!((0..mesh.face_count()).all(|f| edit.normal(f).y > 0.0));
    }
}
