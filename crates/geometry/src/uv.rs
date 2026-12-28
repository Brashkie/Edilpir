//! Coordenadas UV: qué punto de la imagen toca cada esquina de cada cara.

use crate::edit::EditMesh;
use edilpir_kernels::geometry::{Input, Op};
use edilpir_math::Vec3;

/// U crece hacia la derecha de la imagen y V hacia arriba; la imagen ocupa de 0 a 1.
pub type Uv = [f32; 2];

/// Formas de repartir la imagen sobre unas caras. El orden es el del núcleo.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Unwrap {
    /// Desde los tres ejes, según hacia dónde mire cada cara.
    Box,
    /// Trozos casi planos, colocados sin solaparse dentro de la imagen.
    Pieces,
    /// Alrededor del eje Y.
    Cylinder,
    Sphere,
}

impl EditMesh {
    pub fn has_uvs(&self) -> bool {
        !self.uvs.is_empty()
    }

    /// Las de las esquinas de una cara. La malla debe tener UV.
    pub fn face_uvs(&self, face: usize) -> &[Uv] {
        &self.uvs[self.faces.range(face)]
    }

    pub fn face_uvs_mut(&mut self, face: usize) -> &mut [Uv] {
        &mut self.uvs[self.faces.range(face)]
    }

    /// Vuelve a repartir la imagen en las caras que tienen área pero ocupan una
    /// línea en la imagen, como las paredes de una extrusión recién hecha.
    pub fn unfold_flat(&mut self) {
        self.uvs = self.ask(self.input(Op::UnfoldFlat)).uvs().to_vec();
    }

    /// Reparte la imagen sobre las caras indicadas. Las demás no cambian; si no
    /// había UV, se proyectan desde los ejes.
    pub fn unwrap(&mut self, faces: &[usize], how: Unwrap) {
        let list: Vec<u32> = faces.iter().map(|&f| f as u32).collect();
        let input = Input { list: &list, counts: [how as u32, 0, 0, 0, 0], ..self.input(Op::Unwrap) };
        self.uvs = self.ask(input).uvs().to_vec();
    }

    /// Reparte según dónde cae cada punto, por ejemplo en la pantalla.
    pub fn project(&mut self, faces: &[usize], place: impl Fn(Vec3) -> Uv) {
        let list: Vec<u32> = faces.iter().map(|&f| f as u32).collect();
        let corners = faces.iter().flat_map(|&f| &self.faces[f]);
        let places: Vec<Uv> = corners.map(|&v| place(self.positions[v as usize])).collect();
        let input = Input { list: &list, values: places.as_flattened(), ..self.input(Op::Project) };
        self.uvs = self.ask(input).uvs().to_vec();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Mesh, Modifiers, cube, cylinder, plane, sphere};

    /// Doble del área con signo.
    fn area(uvs: &[Uv]) -> f32 {
        let next = uvs.iter().cycle().skip(1);
        uvs.iter().zip(next).map(|(a, b)| a[0] * b[1] - a[1] * b[0]).sum()
    }

    fn each(mesh: &EditMesh) -> impl Iterator<Item = &[Uv]> {
        (0..mesh.faces.len()).map(|f| mesh.face_uvs(f))
    }

    fn mapped(mesh: &Mesh, how: Unwrap) -> EditMesh {
        let mut mesh = EditMesh::from(mesh);
        let all: Vec<usize> = (0..mesh.faces.len()).collect();
        mesh.unwrap(&all, how);
        mesh
    }

    fn total(mesh: &EditMesh) -> f32 {
        each(mesh).map(|u| area(u).abs() * 0.5).sum()
    }

    fn check(mesh: &EditMesh) {
        assert_eq!(mesh.uvs.len(), mesh.faces.corners().len());
        assert!(mesh.uvs.iter().flatten().all(|c| c.is_finite()));
        // Ida y vuelta por la malla que se dibuja.
        let back = EditMesh::from(&mesh.to_mesh().unwrap());
        assert_eq!(&back, mesh);
    }

    #[test]
    fn box_mapping_shows_the_whole_image_on_each_side() {
        let mesh = mapped(&cube(1.0), Unwrap::Box);
        check(&mesh);
        for uvs in each(&mesh) {
            assert!((area(uvs) - 2.0).abs() < 1e-5, "ni reflejada ni recortada: {uvs:?}");
            assert!(uvs.iter().flatten().all(|c| (0.0..=1.0).contains(c)));
        }
    }

    #[test]
    fn pieces_fit_in_the_image_without_overlapping() {
        for mesh in [cube(2.0), sphere(1.0, 24, 12), cylinder(0.5, 3.0, 32)] {
            let mesh = mapped(&mesh, Unwrap::Pieces);
            check(&mesh);
            assert!(mesh.uvs.iter().flatten().all(|c| (0.0..=1.0).contains(c)));
            // Se cuenta cuántas caras cubren cada punto de una rejilla.
            let inside = |u: &[Uv], p: Uv| {
                (0..u.len()).all(|i| {
                    let (a, b) = (u[i], u[(i + 1) % u.len()]);
                    (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]) > 0.0
                })
            };
            let mut used = 0;
            for i in 0..100 * 100 {
                let p = [(i % 100) as f32 / 100.0 + 0.0037, (i / 100) as f32 / 100.0 + 0.0041];
                let count = each(&mesh).filter(|u| inside(u, p)).count();
                assert!(count <= 1, "{p:?}");
                used += count;
            }
            assert!(used > 3500, "aprovecha {used} de 10000");
        }
    }

    #[test]
    fn round_mappings_have_no_face_across_the_whole_image() {
        for (mesh, how) in [(sphere(1.0, 24, 12), Unwrap::Sphere), (cylinder(1.0, 2.0, 24), Unwrap::Cylinder)] {
            let mesh = mapped(&mesh, how);
            check(&mesh);
            for (f, uvs) in each(&mesh).enumerate() {
                assert!(area(uvs) > 0.0, "{how:?}: cara {f} reflejada o vacía");
                let us = uvs.iter().map(|u| u[0]);
                let width = us.clone().fold(f32::MIN, f32::max) - us.fold(f32::MAX, f32::min);
                assert!(width < 0.06 || mesh.faces[f].len() > 4, "{width}");
            }
        }
    }

    #[test]
    fn cutting_and_insetting_do_not_move_the_image() {
        let start = mapped(&cube(1.0), Unwrap::Box);
        let mut results = vec![start.clone(); 4];
        let crossings = results[0].crossings(|p| p.x * 0.8 + p.y + p.z * 0.3 - 0.1);
        results[0].cut(&crossings, &vec![true; crossings.len()]);
        results[1].inset(&[0, 3], 0.2);
        let first = start.edges()[0];
        results[2].loop_cut(first).unwrap();
        results[3].delete_faces(&[1].into());
        for (i, mesh) in results.iter().enumerate() {
            check(mesh);
            let expected = if i == 3 { 5.0 } else { 6.0 };
            assert!((total(mesh) - expected).abs() < 1e-4, "{i}: {}", total(mesh));
            // Cada punto conserva el suyo: basta comparar con la proyección directa.
            let mut again = mesh.clone();
            again.unwrap(&(0..mesh.faces.len()).collect::<Vec<_>>(), Unwrap::Box);
            for (a, b) in mesh.uvs.iter().zip(&again.uvs) {
                assert!((a[0] - b[0]).abs() + (a[1] - b[1]).abs() < 1e-4, "{i}: {a:?} {b:?}");
            }
        }
    }

    #[test]
    fn extruded_walls_continue_the_image() {
        let mut mesh = mapped(&plane(1.0), Unwrap::Box);
        mesh.extrude_faces(&[0]);
        for &v in &mesh.faces[0] {
            mesh.positions[v as usize].y += 0.5;
        }
        mesh.unfold_flat();
        check(&mesh);
        // Cuatro paredes de 1 x 0,5, sin estirar ni reflejar.
        for uvs in each(&mesh).skip(1) {
            assert!((area(uvs) - 1.0).abs() < 1e-4, "{uvs:?}");
        }
        let mut mesh = mapped(&cube(1.0), Unwrap::Pieces);
        let edge = mesh.edges()[0];
        mesh.bevel(&[edge], 0.1, 3).unwrap();
        check(&mesh);
        mesh.merge(&[0, 1]);
        check(&mesh);
    }

    #[test]
    fn modifiers_and_subdivision_keep_uvs() {
        let mut shifted = mapped(&cube(1.0), Unwrap::Box);
        shifted.positions.iter_mut().for_each(|p| p.x += 0.25);
        let quads = shifted.to_mesh().unwrap();
        let triangles =
            Mesh::mapped(quads.positions().to_vec(), quads.triangles().to_vec(), quads.uvs().unwrap().to_vec())
                .unwrap();
        for mesh in [quads, triangles] {
            let m = Modifiers { mirror: [true, false, false], smooth: 1, count: 3, ..Default::default() };
            let result = EditMesh::from(&mesh.modified(&m).unwrap());
            check(&result);
            // Tres cuartos de cuatro caras y la de fuera, por dos mitades y tres copias.
            assert!((total(&result) - (4.0 * 0.75 + 1.0) * 6.0).abs() < 1e-3, "{}", total(&result));
        }
    }
}
