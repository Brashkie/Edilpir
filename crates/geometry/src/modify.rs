//! Modificadores: cambios que se recalculan sobre una malla sin perderla.

use crate::Mesh;
use edilpir_kernels::geometry::{self as native, Input, Op};
use edilpir_math::{Vec3, vec3};

/// Se aplican en este orden, en el espacio del objeto.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Modifiers {
    /// Simetría por los planos X = 0, Y = 0 y Z = 0.
    pub mirror: [bool; 3],
    /// Niveles de subdivisión suave.
    pub smooth: u32,
    /// Ejemplares en total, cada uno a `offset` del anterior.
    pub count: u32,
    pub offset: Vec3,
}

impl Default for Modifiers {
    fn default() -> Self {
        Modifiers { mirror: [false; 3], smooth: 0, count: 1, offset: vec3(1.5, 0.0, 0.0) }
    }
}

impl Modifiers {
    /// Si cambian algo.
    pub fn is_active(&self) -> bool {
        self.mirror.contains(&true) || self.smooth > 0 || self.count > 1
    }
}

impl Mesh {
    /// Falla, sin gastar memoria, si el resultado sería demasiado grande.
    pub fn modified(&self, m: &Modifiers) -> Result<Mesh, String> {
        if !m.is_active() {
            return Ok(self.clone());
        }
        let corners = self.corner_uvs();
        let [x, y, z] = m.mirror.map(u32::from);
        let [dx, dy, dz] = m.offset.to_array();
        let input = Input {
            counts: [x, y, z, m.smooth, m.count],
            numbers: [dx, dy, dz, 0.0],
            ..self.input(Op::Modify, &corners)
        };
        Ok(Mesh::from_native(&native::run(&input)?))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::edit::tests::{assert_closed, volume};
    use crate::{EditMesh, cube, plane, sphere};

    fn moved(mesh: &Mesh, d: Vec3) -> Mesh {
        let mut mesh = EditMesh::from(mesh);
        mesh.positions.iter_mut().for_each(|p| *p += d);
        mesh.to_mesh().unwrap()
    }

    fn mirror(axes: [bool; 3]) -> Modifiers {
        Modifiers { mirror: axes, ..Default::default() }
    }

    #[test]
    fn mirroring_cuts_welds_and_keeps_the_body_closed() {
        // (desplazamiento, volumen esperado tras reflejar en X)
        for (x, expected) in [(0.3, 1.6), (-0.3, 0.4), (0.5, 2.0), (-0.5, 2.0), (2.0, 2.0), (-2.0, 2.0)] {
            let mesh = moved(&cube(1.0), vec3(x, 0.0, 0.0)).modified(&mirror([true, false, false])).unwrap();
            assert_closed(&EditMesh::from(&mesh));
            assert!((volume(&mesh) - expected).abs() < 1e-4, "{x}: {}", volume(&mesh));
            let (lo, hi) = mesh.bounds().unwrap();
            assert!((lo.x + hi.x).abs() < 1e-6);
            // Pegadas por el plano no debe quedar una pared dentro.
            let inside = mesh.positions().iter().filter(|p| p.x == 0.0).count();
            assert_eq!(inside, if x.abs() > 1.0 { 0 } else { 4 }, "{x}");
        }
    }

    #[test]
    fn three_mirrors_and_smoothing_work_on_round_bodies() {
        let ball = moved(&sphere(1.0, 24, 12), vec3(0.4, 0.3, 0.2));
        let m = Modifiers { smooth: 1, ..mirror([true; 3]) };
        let mesh = ball.modified(&m).unwrap();
        assert_closed(&EditMesh::from(&mesh));
        assert!(volume(&mesh) > volume(&ball));
        let flat = plane(2.0);
        let area = |m: &Mesh| m.bounds().unwrap();
        let same = flat.modified(&mirror([false, true, false])).unwrap();
        assert_eq!((same.face_count(), area(&same)), (flat.face_count(), area(&flat)));
        assert_eq!(area(&flat.modified(&mirror([true, false, true])).unwrap()), area(&flat));
        assert!(Mesh::default().modified(&mirror([true; 3])).is_ok());
    }

    #[test]
    fn repeating_is_exact_and_limited() {
        let m = Modifiers { count: 5, offset: vec3(2.0, 1.0, 0.0), ..Default::default() };
        let mesh = cube(1.0).modified(&m).unwrap();
        assert_eq!((mesh.face_count(), mesh.positions().len()), (30, 40));
        assert_eq!(mesh.bounds().unwrap().1, vec3(8.5, 4.5, 0.5));
        assert!(cube(1.0).modified(&Modifiers { count: u32::MAX, ..m }).is_err());
        assert!(cube(1.0).modified(&Modifiers { smooth: 30, ..m }).is_err());
        let far = Modifiers { offset: vec3(f32::MAX, 0.0, 0.0), ..m };
        assert!(cube(1.0).modified(&far).is_err(), "posiciones infinitas");
        assert!(!Modifiers::default().is_active());
    }
}
