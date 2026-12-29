//! Romper una malla en pedazos.

use crate::{Faces, Mesh, Solid};
use edilpir_kernels::shatter::{self, Breaking};
use edilpir_kernels::tasks::Pool;
use edilpir_math::{Affine, Vec3};

/// Triángulos que se pueden repasar entre todas las piezas: por encima se tardarían minutos.
const MOST_WORK: usize = 60_000_000;

impl Mesh {
    /// Los pedazos, cerrados si lo está la malla, y juntos la llenan. Las caras que ya había
    /// conservan sus UV.
    pub fn shattered(&self, how: &Breaking, pool: &Pool) -> Result<Vec<Mesh>, String> {
        let cells = shatter::cells(Vec3::arrays(self.positions()), self.triangles(), how);
        if cells.len() * self.triangles().len() > MOST_WORK {
            return Err("son demasiados pedazos para una malla tan grande".into());
        }
        let still = Affine::rotation(Vec3::ZERO);
        let mut pieces: Vec<Result<Option<Mesh>, String>> = cells.iter().map(|_| Ok(None)).collect();
        pool.for_each_mut(&mut pieces, |i, out| {
            let cell = &cells[i];
            let faces = Faces::from_lists(cell.corners.clone(), cell.ends.clone());
            *out = Mesh::from_faces(Vec3::list(&cell.positions), faces)
                .and_then(|cell| self.combined(&cell, &still, Solid::Intersect))
                .map(|(mesh, _)| (mesh.face_count() > 3).then_some(mesh));
        });
        pieces.into_iter().filter_map(Result::transpose).collect()
    }

    /// Lo que encierra, con signo.
    pub fn volume(&self) -> f32 {
        let p = self.positions();
        let origin = p.first().copied().unwrap_or_default();
        let part = |t: &[u32; 3]| {
            let [a, b, c] = t.map(|i| p[i as usize] - origin);
            a.dot(b.cross(c)) as f64
        };
        (self.triangles().iter().map(part).sum::<f64>() / 6.0) as f32
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::edit::tests::assert_closed;
    use crate::{EditMesh, cube, sphere, torus};
    use edilpir_kernels::shatter::BreakKind;

    #[test]
    fn pieces_are_closed_and_fill_the_object() {
        let pool = Pool::new(4);
        for mesh in [cube(1.0), torus(1.0, 0.3, 24, 12), sphere(1.0, 24, 12)] {
            for kind in [BreakKind::Chunks, BreakKind::Hit, BreakKind::Splinters, BreakKind::Bricks] {
                let how = Breaking { kind, count: 20, gap: 0.0, from: [1.0, 0.0, 0.0], ..Breaking::default() };
                let pieces = mesh.shattered(&how, &pool).unwrap();
                assert!((8..=60).contains(&pieces.len()), "{kind:?} {}", pieces.len());
                let sum: f32 = pieces.iter().map(Mesh::volume).sum();
                assert!((sum / mesh.volume() - 1.0).abs() < 2e-3, "{kind:?} {sum} {}", mesh.volume());
                for piece in &pieces {
                    assert!(piece.volume() > 0.0);
                    assert_closed(&EditMesh::from(piece));
                }
                // Y un pedazo se puede volver a romper.
                let again = pieces[0].shattered(&Breaking { count: 5, ..how }, &pool).unwrap();
                let sum: f32 = again.iter().map(Mesh::volume).sum();
                assert!((sum / pieces[0].volume() - 1.0).abs() < 5e-3);
            }
        }
        assert!(Mesh::default().shattered(&Breaking::default(), &pool).unwrap().is_empty());
    }
}
