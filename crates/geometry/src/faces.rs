use std::sync::Arc;

/// Lista compacta de polígonos de tres o más lados. Copiarla no cuesta nada: las
/// copias comparten los datos hasta que una cambia.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Faces(Arc<Lists>);

/// Con `Eq`, dos copias de la misma lista se comparan sin recorrerla.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Lists {
    /// Final de cada cara dentro de `corners`.
    ends: Vec<u32>,
    corners: Vec<u32>,
}

impl Faces {
    pub fn with_capacity(faces: usize, corners: usize) -> Faces {
        Faces::of(Vec::with_capacity(corners), Vec::with_capacity(faces))
    }

    fn of(corners: Vec<u32>, ends: Vec<u32>) -> Faces {
        Faces(Arc::new(Lists { ends, corners }))
    }

    pub(crate) fn from_triangles(triangles: &[[u32; 3]]) -> Faces {
        let ends = (1..=triangles.len() as u32).map(|i| i * 3).collect();
        Faces::of(triangles.as_flattened().to_vec(), ends)
    }

    /// Las que devuelve el núcleo, que ya cumplen las reglas.
    pub(crate) fn from_native(corners: &[u32], ends: &[u32]) -> Faces {
        Faces::of(corners.to_vec(), ends.to_vec())
    }

    /// Con dónde acaba cada una en `corners`. Que sea válida lo comprueba la malla.
    pub fn from_lists(corners: Vec<u32>, ends: Vec<u32>) -> Faces {
        Faces::of(corners, ends)
    }

    /// Las caras de menos de tres lados se ignoran.
    pub fn push(&mut self, face: &[u32]) {
        if face.len() >= 3 {
            let own = Arc::make_mut(&mut self.0);
            own.corners.extend(face);
            own.ends.push(own.corners.len() as u32);
        }
    }

    /// Si las dos listas son la misma en memoria.
    pub(crate) fn shares(&self, other: &Faces) -> bool {
        Arc::ptr_eq(&self.0, &other.0)
    }

    pub fn len(&self) -> usize {
        self.0.ends.len()
    }

    pub fn is_empty(&self) -> bool {
        self.0.ends.is_empty()
    }

    pub fn corners(&self) -> &[u32] {
        &self.0.corners
    }

    /// Dónde acaba cada una en `corners`.
    pub fn ends(&self) -> &[u32] {
        &self.0.ends
    }

    /// Dónde están en `corners` las esquinas de una cara.
    pub fn range(&self, face: usize) -> std::ops::Range<usize> {
        let start = if face == 0 { 0 } else { self.0.ends[face - 1] };
        start as usize..self.0.ends[face] as usize
    }

    pub fn iter(&self) -> impl ExactSizeIterator<Item = &[u32]> + Clone {
        let mut start = 0;
        self.0.ends.iter().map(move |&end| {
            let face = &self.0.corners[start..end as usize];
            start = end as usize;
            face
        })
    }
}

impl std::ops::Index<usize> for Faces {
    type Output = [u32];

    fn index(&self, face: usize) -> &[u32] {
        &self.0.corners[self.range(face)]
    }
}

impl<F: AsRef<[u32]>> FromIterator<F> for Faces {
    fn from_iter<I: IntoIterator<Item = F>>(faces: I) -> Faces {
        let mut list = Faces::default();
        faces.into_iter().for_each(|f| list.push(f.as_ref()));
        list
    }
}

#[cfg(test)]
mod tests {
    use crate::{EditMesh, Faces, Mesh};
    use edilpir_math::{Vec3, vec3};

    #[test]
    fn concave_polygons_keep_their_area() {
        let shapes: [&[(f32, f32)]; 3] = [
            &[(0., 0.), (4., 0.), (4., 4.), (3., 1.)],
            &[(0., 0.), (4., 0.), (4., 4.), (3., 4.), (3., 1.), (1., 1.), (1., 4.), (0., 4.)],
            &[(0., 0.), (1., 0.), (2., 0.), (3., 0.), (3., 3.), (1.5, 0.5), (0., 3.)],
        ];
        for shape in shapes {
            let positions: Vec<Vec3> = shape.iter().map(|&(x, y)| vec3(x, y, 0.0)).collect();
            let face: Vec<u32> = (0..positions.len() as u32).collect();
            let mesh = EditMesh { positions, faces: [&face].into_iter().collect(), uvs: Vec::new() };
            let triangles = EditMesh {
                faces: mesh.to_mesh().unwrap().triangles().iter().collect(),
                ..mesh.clone()
            };
            assert_eq!(triangles.faces.len(), face.len() - 2);
            let areas: Vec<f32> = (0..face.len() - 2).map(|f| triangles.normal(f).z).collect();
            assert!(areas.iter().all(|&a| a >= 0.0), "{areas:?}");
            assert!((areas.iter().sum::<f32>() - mesh.normal(0).z).abs() < 1e-4);
        }
    }

    #[test]
    fn degenerate_polygons_still_give_triangles() {
        let faces: Faces = [[0, 1, 2, 3, 4, 5]].iter().collect();
        assert_eq!(Mesh::from_faces(vec![Vec3::ONE; 6], faces).unwrap().triangles().len(), 4);
    }
}
