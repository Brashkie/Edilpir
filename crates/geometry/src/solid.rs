//! Suma, resta e intersección de dos mallas (`crates/kernels/native/solid.zig`).

use crate::Mesh;
use edilpir_kernels::geometry::{self as native, Input, Op};
use edilpir_math::{Affine, Vec3};

#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(u32)]
pub enum Solid {
    Join,
    Subtract,
    Intersect,
}

impl Mesh {
    /// Combina esta malla con otra, colocada antes con `place`. Las caras que no toca la
    /// otra se quedan como estaban. Devuelve también cuántas aristas han quedado abiertas
    /// que antes no lo estaban: con cuerpos cerrados, ninguna.
    pub fn combined(&self, other: &Mesh, place: &Affine, how: Solid) -> Result<(Mesh, u32), String> {
        let placed: Vec<Vec3> = other.positions().iter().map(|&p| place.point(p)).collect();
        // Un reflejo le daría la vuelta a las caras.
        let turned = place.determinant() < 0.0;
        let own = self.positions().len();
        let mut positions = self.positions().to_vec();
        positions.extend(placed);
        let (mut corners, mut ends) = (Vec::new(), Vec::new());
        // Si solo la otra tiene UV se pierden; si solo las tiene esta, a las caras nuevas
        // se les reparte la imagen después.
        let (uvs, rest) = (self.corner_uvs(), other.corner_uvs());
        let mut all = uvs.clone();
        for (mesh, first, turned) in [(self, 0, false), (other, own as u32, turned)] {
            let input = mesh.input(Op::Finish, &[]);
            let starts = std::iter::once(0).chain(input.ends.iter().map(|&e| e as usize));
            let faces: Vec<(usize, usize)> = if input.ends.is_empty() {
                (0..input.corners.len() / 3).map(|t| (t * 3, t * 3 + 3)).collect()
            } else {
                starts.zip(input.ends.iter().map(|&e| e as usize)).collect()
            };
            for (from, to) in faces {
                for i in 0..to - from {
                    let at = if turned { to - 1 - i } else { from + i };
                    corners.push(input.corners[at] + first);
                    if first > 0 && !uvs.is_empty() {
                        all.push(rest.get(at).copied().unwrap_or_default());
                    }
                }
                ends.push(corners.len() as u32);
            }
        }
        let input = Input {
            op: Op::Solid,
            positions: Vec3::arrays(&positions),
            corners: &corners,
            ends: &ends,
            uvs: &all,
            counts: [how as u32, own as u32, self.face_count() as u32, 0, 0],
            ..Default::default()
        };
        let output = native::run(&input)?;
        Ok((Mesh::from_native(&output), output.number().unwrap_or(0)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::edit::tests::{assert_closed, volume};
    use crate::{EditMesh, cube, cylinder, plane, sphere, torus};
    use edilpir_math::vec3;

    fn at(p: Vec3) -> Affine {
        Affine { t: p, ..Affine::rotation(Vec3::ZERO) }
    }

    fn both(a: &Mesh, b: &Mesh, place: &Affine, how: Solid) -> Mesh {
        let (mesh, open) = a.combined(b, place, how).unwrap();
        assert_eq!(open, 0, "{how:?}");
        assert_closed(&EditMesh::from(&mesh));
        mesh
    }

    fn size(mesh: &Mesh) -> f32 {
        volume(mesh)
    }

    #[test]
    fn boxes_give_exact_volumes_and_clean_faces() {
        let c = cube(1.0);
        let corner = at(vec3(0.5, 0.5, 0.5));
        for (how, expected, faces) in [(Solid::Join, 1.875, 12), (Solid::Subtract, 0.875, 9), (Solid::Intersect, 0.125, 6)] {
            let mesh = both(&c, &c, &corner, how);
            assert!((size(&mesh) - expected).abs() < 1e-5, "{how:?}: {}", size(&mesh));
            assert_eq!(mesh.face_count(), faces, "{how:?}");
        }
    }

    #[test]
    fn flush_faces_equal_bodies_and_separate_ones() {
        let c = cube(1.0);
        // Pegados: queda una caja doble, sin pared en medio.
        let mesh = both(&c, &c, &at(vec3(1.0, 0.0, 0.0)), Solid::Join);
        assert!((size(&mesh) - 2.0).abs() < 1e-5);
        // Uno más pequeño apoyado encima, y el mismo hueco a ras.
        let small = cube(0.5);
        for (y, how, expected) in [(0.75, Solid::Join, 1.125), (0.25, Solid::Subtract, 0.875), (0.25, Solid::Join, 1.0)] {
            assert!((size(&both(&c, &small, &at(vec3(0.0, y, 0.0)), how)) - expected).abs() < 1e-5, "{how:?} {y}");
        }
        assert!((size(&both(&c, &c, &at(Vec3::ZERO), Solid::Join)) - 1.0).abs() < 1e-5);
        assert_eq!(c.combined(&c, &at(Vec3::ZERO), Solid::Subtract).unwrap().0.face_count(), 0);
        // Lejos, y uno dentro de otro.
        assert!((size(&both(&c, &c, &at(vec3(5.0, 0.0, 0.0)), Solid::Join)) - 2.0).abs() < 1e-5);
        assert_eq!(c.combined(&c, &at(vec3(5.0, 0.0, 0.0)), Solid::Intersect).unwrap().0.face_count(), 0);
        assert!((size(&both(&c, &small, &at(Vec3::ZERO), Solid::Subtract)) - 0.875).abs() < 1e-5);
    }

    #[test]
    fn round_bodies_at_any_angle_stay_closed() {
        let bodies = [cube(1.0), sphere(0.6, 24, 12), cylinder(0.3, 2.0, 24), torus(0.5, 0.2, 24, 12)];
        let mut random = 7u32;
        let mut next = || {
            random = random.wrapping_mul(1664525).wrapping_add(1013904223);
            (random >> 8) as f32 / (1 << 24) as f32
        };
        for round in 0..160 {
            let (a, b) = (&bodies[round % 4], &bodies[round / 4 % 4]);
            let turn = vec3(next(), next(), next()) * 6.0;
            let mut place = Affine { t: vec3(next(), next(), next()) * 0.8, ..Affine::rotation(turn) };
            if round % 5 == 0 {
                place.x = -place.x;
            }
            let [join, less, common] =
                [Solid::Join, Solid::Subtract, Solid::Intersect].map(|how| size(&both(a, b, &place, how)));
            let (va, vb) = (size(a), size(b));
            assert!((join + common - va - vb).abs() < 2e-3 && (less + common - va).abs() < 2e-3, "{round}: {join} {less} {common}");
        }
    }

    /// Encadena operaciones, la mitad con cuerpos alineados que se tocan a ras.
    #[test]
    fn chains_of_operations_keep_the_exact_volume() {
        let bodies = [cube(1.0), sphere(0.6, 16, 8), cylinder(0.3, 2.0, 12), torus(0.5, 0.2, 16, 8), cube(0.5)];
        let mut random = 77u32;
        let mut next = || {
            random = random.wrapping_mul(1664525).wrapping_add(1013904223);
            (random >> 8) as f32 / (1 << 24) as f32
        };
        let mut a = bodies[0].clone();
        for round in 0..400 {
            if round % 4 == 0 {
                a = bodies[round / 4 % 5].clone();
            }
            let b = &bodies[(next() * 5.0) as usize];
            let mut turn = vec3(next(), next(), next()) * 6.0;
            let mut t = vec3(next() - 0.5, next() - 0.5, next() - 0.5) * 2.0;
            if round % 8 < 4 {
                let quarter = |x: f32| x.floor() * std::f32::consts::FRAC_PI_2;
                (turn, t) = (vec3(quarter(turn.x), quarter(turn.y), quarter(turn.z)), t * 8.0);
                t = vec3(t.x.round(), t.y.round(), t.z.round()) * 0.125;
            }
            let place = Affine { t, ..Affine::rotation(turn) };
            let all = [Solid::Join, Solid::Subtract, Solid::Intersect].map(|how| a.combined(b, &place, how).unwrap());
            assert!(all.iter().all(|(_, open)| *open == 0), "{round}");
            let [join, less, common] = all.each_ref().map(|(mesh, _)| size(mesh));
            assert!((join + common - size(&a) - size(b)).abs() < 3e-3, "{round}: {join} {common}");
            assert!((less + common - size(&a)).abs() < 3e-3, "{round}: {less} {common}");
            let [join, less, _] = all;
            let new = if round % 2 == 0 { less.0 } else { join.0 };
            if new.face_count() > 0 {
                a = new;
            }
        }
    }

    #[test]
    fn image_coordinates_survive_and_open_meshes_do_not_fail() {
        let c = {
            let mut mesh = EditMesh::from(&cube(1.0));
            mesh.unwrap(&[0, 1, 2, 3, 4, 5], crate::Unwrap::Box);
            mesh.to_mesh().unwrap()
        };
        let mesh = both(&c, &cylinder(0.2, 3.0, 16), &at(Vec3::ZERO), Solid::Subtract);
        assert!(mesh.uvs().is_some_and(|u| u.len() == mesh.triangles().len()));
        assert!(plane(2.0).combined(&cube(1.0), &at(Vec3::ZERO), Solid::Subtract).unwrap().0.face_count() > 0);
        assert!(cube(1.0).combined(&Mesh::default(), &at(Vec3::ZERO), Solid::Join).unwrap().0.face_count() == 6);
    }
}
