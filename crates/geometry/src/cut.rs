//! Corte de polígonos por un plano.

use crate::edit::{Edge, EditMesh};
use edilpir_kernels::geometry::{Input, NONE, Op};
use edilpir_math::Vec3;

/// Dónde cruza el plano la malla.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Place {
    Vertex(u32),
    Edge(Edge),
}

#[derive(Clone, Copy, Debug)]
pub struct Crossing {
    pub place: Place,
    pub point: Vec3,
}

impl EditMesh {
    /// Cruces con un plano. `side` es la distancia con signo a él, y exactamente
    /// 0 en los vértices que se consideran encima.
    pub fn crossings(&self, side: impl Fn(Vec3) -> f32) -> Vec<Crossing> {
        let sides: Vec<f32> = self.positions.iter().map(|&p| side(p)).collect();
        let output = self.ask(Input { values: &sides, ..self.input(Op::Crossings) });
        let places = output.picked().as_chunks().0.iter().map(|&[a, b]| {
            if b == NONE { Place::Vertex(a) } else { Place::Edge([a, b]) }
        });
        let points = output.positions().iter().map(|&p| Vec3::from_array(p));
        places.zip(points).map(|(place, point)| Crossing { place, point }).collect()
    }

    /// Divide las caras por las rectas que unen cruces consecutivos, si ambos
    /// están aceptados. `crossings` debe venir completo del mismo plano, para
    /// saber qué tramos de una cara cóncava quedan dentro de ella. Devuelve las
    /// aristas del corte.
    pub fn cut(&mut self, crossings: &[Crossing], accepted: &[bool]) -> Vec<Edge> {
        assert_eq!(crossings.len(), accepted.len());
        let list = crossings.iter().zip(accepted).map(|(c, &yes)| match c.place {
            Place::Vertex(v) => [v, NONE, yes as u32],
            Place::Edge([a, b]) => [a, b, yes as u32],
        });
        let list: Vec<[u32; 3]> = list.collect();
        let points: Vec<[f32; 3]> = crossings.iter().map(|c| c.point.to_array()).collect();
        let input =
            Input { list: list.as_flattened(), values: points.as_flattened(), ..self.input(Op::Cut) };
        let output = self.ask(input);
        self.take(&output);
        output.picked().as_chunks().0.to_vec()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::edit::tests::{assert_closed, volume};
    use crate::{cube, torus};
    use edilpir_math::vec3;

    fn cut_all(mesh: &mut EditMesh, side: impl Fn(Vec3) -> f32) -> Vec<Edge> {
        let crossings = mesh.crossings(side);
        let all = vec![true; crossings.len()];
        mesh.cut(&crossings, &all)
    }

    #[test]
    fn cutting_through_keeps_shape_and_topology() {
        let mut mesh = EditMesh::from(&cube(2.0));
        assert_eq!(cut_all(&mut mesh, |p| p.x - 0.3 + p.y * 0.2).len(), 4);
        assert_closed(&mesh);
        assert_eq!((mesh.positions.len(), mesh.faces.len()), (12, 10));
        assert!((volume(&mesh.to_mesh().unwrap()) - 8.0).abs() < 1e-4);
        // Por dos aristas opuestas: divide dos caras sin crear vértices.
        let mut mesh = EditMesh::from(&cube(2.0));
        assert_eq!(cut_all(&mut mesh, |p| p.x - p.y).len(), 2);
        assert_eq!((mesh.positions.len(), mesh.faces.len()), (8, 8));
        assert_closed(&mesh);
        // Repetir el corte no cambia nada.
        let before = mesh.clone();
        cut_all(&mut mesh, |p| p.x - p.y);
        assert_eq!(mesh, before);
    }

    #[test]
    fn partial_cuts_stay_closed() {
        let mut mesh = EditMesh::from(&torus(1.0, 0.4, 24, 12));
        let before = volume(&mesh.to_mesh().unwrap());
        for k in 0..8 {
            let direction = vec3((k as f32).cos(), (k as f32 * 2.1).sin(), 0.7).normalized();
            let crossings = mesh.crossings(|p| p.dot(direction) - 0.1);
            let accepted: Vec<bool> = crossings.iter().map(|c| c.point.x > 0.2).collect();
            assert!(!mesh.cut(&crossings, &accepted).is_empty());
            assert_closed(&mesh);
        }
        assert!((volume(&mesh.to_mesh().unwrap()) - before).abs() < 0.02 * before);
    }

    #[test]
    fn concave_faces_are_cut_only_inside() {
        // Una U: el corte horizontal atraviesa los dos brazos, no el hueco.
        let points =
            [(0., 0.), (3., 0.), (3., 3.), (2., 3.), (2., 1.), (1., 1.), (1., 3.), (0., 3.)];
        let positions = points.map(|(x, y)| vec3(x, y, 0.0)).to_vec();
        let mut mesh = EditMesh { positions, faces: [[0, 1, 2, 3, 4, 5, 6, 7]].iter().collect(), uvs: Vec::new() };
        assert_eq!(cut_all(&mut mesh, |p| p.y - 2.0).len(), 2);
        let mut sizes: Vec<usize> = mesh.faces.iter().map(<[u32]>::len).collect();
        sizes.sort_unstable();
        assert_eq!(sizes, [4, 4, 8]);
        let area: f32 = (0..3).map(|f| mesh.normal(f).z * 0.5).sum();
        assert!((area - 7.0).abs() < 1e-5);
    }
}
