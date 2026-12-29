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
    /// Ancho con el que se redondean las esquinas, y en cuántos tramos.
    pub round: f32,
    pub steps: u32,
    /// Grosor hacia dentro; negativo, hacia fuera.
    pub thick: f32,
    /// Eje a lo largo del que se tuerce (en radianes) y se afina (de -1 a 1).
    pub axis: u32,
    pub twist: f32,
    pub taper: f32,
    /// Copias en corona alrededor del eje Y, y a qué distancia.
    pub ring: u32,
    pub radius: f32,
    /// Ángulo que se dobla a lo largo de `axis`, y hacia qué lado, en radianes.
    pub bend: f32,
    pub lean: f32,
    /// Alto del relieve de ruido y ancho de sus bultos.
    pub bumps: f32,
    pub grain: f32,
}


impl Default for Modifiers {
    fn default() -> Self {
        Modifiers {
            mirror: [false; 3],
            smooth: 0,
            count: 1,
            offset: vec3(1.5, 0.0, 0.0),
            round: 0.0,
            steps: 3,
            thick: 0.0,
            axis: 1,
            twist: 0.0,
            taper: 0.0,
            ring: 1,
            radius: 2.0,
            bend: 0.0,
            lean: 0.0,
            bumps: 0.0,
            grain: 0.5,
        }

    }
}

impl Modifiers {
    /// Si cambian algo.
    pub fn is_active(&self) -> bool {
        self.mirror.contains(&true) || self.smooth > 0 || self.count > 1 || self.has_more()
    }

    /// Si usa algo más que espejo, suavizado y copias en fila.
    pub fn has_more(&self) -> bool {
        self.round > 0.0
            || self.ring > 1
            || [self.thick, self.twist, self.taper, self.bend, self.bumps].iter().any(|v| *v != 0.0)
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
        let list = [m.steps, m.axis, m.ring];
        let values = [m.round, m.thick, m.twist, m.taper, m.radius, m.bend, m.lean, m.bumps, m.grain];
        let input = Input {
            list: &list,
            values: &values,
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

    #[test]
    fn rounding_and_thickness_keep_bodies_closed() {
        let c = cube(1.0);
        let round = c.modified(&Modifiers { round: 0.1, steps: 3, ..Default::default() }).unwrap();
        assert_closed(&EditMesh::from(&round));
        assert!(volume(&round) < 0.99 && volume(&round) > 0.9);
        // Una caja con paredes de 0,1 pesa lo que la llena menos el hueco.
        let hollow = c.modified(&Modifiers { thick: 0.1, ..Default::default() }).unwrap();
        assert!((volume(&hollow) - (1.0 - 0.512)).abs() < 1e-4, "{}", volume(&hollow));
        let grown = c.modified(&Modifiers { thick: -0.1, ..Default::default() }).unwrap();
        assert!((volume(&grown) - (1.728 - 1.0)).abs() < 1e-4, "{}", volume(&grown));
        // Una hoja abierta se convierte en un cuerpo cerrado, en los dos sentidos.
        for thick in [0.2, -0.2] {
            let slab = plane(1.0).modified(&Modifiers { thick, ..Default::default() }).unwrap();
            assert_closed(&EditMesh::from(&slab));
            assert!((volume(&slab) - 0.2).abs() < 1e-5, "{}", volume(&slab));
        }
        // Lo que tiene bordes abiertos se redondea donde se puede, y una bola, en nada.
        assert!(plane(1.0).modified(&Modifiers { round: 0.1, ..Default::default() }).is_ok());
        let ball = sphere(1.0, 32, 16);
        assert_eq!(ball.modified(&Modifiers { round: 0.1, ..Default::default() }).unwrap().positions(), ball.positions());
    }

    #[test]
    fn twist_taper_and_ring() {
        let c = cube(1.0);
        let twisted = c.modified(&Modifiers { twist: std::f32::consts::FRAC_PI_2, ..Default::default() }).unwrap();
        assert!(twisted.positions().iter().zip(c.positions()).all(|(p, q)| p.y == q.y && (p.length() - q.length()).abs() < 1e-5));
        let tapered = c.modified(&Modifiers { taper: 0.5, ..Default::default() }).unwrap();
        let (low, high) = tapered.bounds().unwrap();
        assert!((high.x - 0.75).abs() < 1e-5 && (low.y + 0.5).abs() < 1e-6 && volume(&tapered) > 1.0);
        let ring = c.modified(&Modifiers { ring: 6, radius: 3.0, ..Default::default() }).unwrap();
        assert_closed(&EditMesh::from(&ring));
        assert!((volume(&ring) - 6.0).abs() < 1e-3 && (ring.bounds().unwrap().1.x - 3.5).abs() < 1e-5);
        assert!(c.modified(&Modifiers { ring: u32::MAX, ..Default::default() }).is_err());
        assert!(c.modified(&Modifiers { twist: f32::NAN, ..Default::default() }).is_err());
    }

    /// Un cilindro largo doblado hasta cerrar la vuelta es un anillo con el mismo volumen.
    #[test]
    fn bending_keeps_length_and_volume() {
        let bar = crate::cube(1.0).modified(&Modifiers { smooth: 3, ..Default::default() }).unwrap();
        let mut long = EditMesh::from(&bar);
        long.positions.iter_mut().for_each(|p| p.y *= 8.0);
        let long = long.to_mesh().unwrap();
        for (bend, lean) in [(0.001, 0.0), (1.0, 0.0), (-1.5, 1.0), (2.0, 4.0)] {
            let bent = long.modified(&Modifiers { bend, lean, ..Default::default() }).unwrap();
            assert_closed(&EditMesh::from(&bent));
            assert!((volume(&bent) / volume(&long) - 1.0).abs() < 0.02, "{bend}: {}", volume(&bent));
        }
        let (low, high) = long.modified(&Modifiers { bend: 1.0, ..Default::default() }).unwrap().bounds().unwrap();
        assert!(high.y - low.y < 8.0 * 0.99);
        assert!(long.modified(&Modifiers { bend: f32::INFINITY, ..Default::default() }).is_err());
    }

    #[test]
    fn bumps_stay_within_their_height_and_keep_bodies_closed() {
        let ball = sphere(1.0, 64, 32);
        let rough = ball.modified(&Modifiers { bumps: 0.2, ..Default::default() }).unwrap();
        assert_closed(&EditMesh::from(&rough));
        let (mut low, mut high) = (f32::MAX, 0.0f32);
        for (p, q) in rough.positions().iter().zip(ball.positions()) {
            let moved = (*p - *q).length();
            assert!(moved <= 0.2001);
            (low, high) = (low.min(p.length()), high.max(p.length()));
        }
        assert!(low < 0.95 && high > 1.05, "{low} {high}");
    }
}
