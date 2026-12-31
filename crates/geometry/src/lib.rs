//! Mallas de polígonos, primitivas, edición y subdivisión.
//!
//! El cálculo está en el núcleo en Zig (`crates/kernels/native/geometry.zig`).
//! Aquí se guardan las mallas y se ofrecen sus operaciones al resto.

mod cut;
mod edit;
mod faces;
mod hair;
mod swarm;
mod modify;
mod primitives;
mod shatter;
mod solid;
mod uv;

pub use cut::{Crossing, Place};
pub use edit::{Edge, EditMesh, edge};
pub use faces::Faces;
pub use modify::Modifiers;
pub use primitives::{cone, cube, cylinder, plane, sphere, torus};
pub use solid::Solid;
pub use uv::{Unwrap, Uv};
pub use edilpir_kernels::shatter::{BreakKind, Breaking};

use edilpir_kernels::geometry::{self as native, Input, Op, Output};
use edilpir_math::Vec3;
use std::sync::{Arc, OnceLock};

const VALID: &str = "índices válidos y memoria suficiente";

/// Malla inmutable. Guarda los polígonos con los que se modela y los triángulos
/// con los que se dibuja.
///
/// Invariante: todo índice es menor que `positions().len()`, todas las
/// posiciones son finitas y cada cara de `n` lados produce, en orden, `n - 2`
/// triángulos seguidos.
///
/// Las versiones de una malla en las que solo cambian las posiciones comparten el resto.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Mesh {
    positions: Vec<Vec3>,
    triangles: Arc<Vec<[u32; 3]>>,
    /// `None` si cada triángulo es una cara.
    faces: Option<Faces>,
    /// Por triángulo, las de sus tres esquinas.
    uvs: Option<Arc<Vec<[Uv; 3]>>>,
    bounds: Option<(Vec3, Vec3)>,
    smooth: Smooth,
}

impl Mesh {
    pub fn new(positions: Vec<Vec3>, triangles: Vec<[u32; 3]>) -> Result<Mesh, String> {
        let input = Input {
            positions: Vec3::arrays(&positions),
            corners: triangles.as_flattened(),
            ..Default::default()
        };
        let bounds = bounds(&native::run(&input)?, &positions);
        Ok(Mesh { positions, triangles: triangles.into(), faces: None, uvs: None, bounds, smooth: Smooth::default() })
    }

    /// Triángulos con UV.
    pub fn mapped(
        positions: Vec<Vec3>,
        triangles: Vec<[u32; 3]>,
        uvs: Vec<[Uv; 3]>,
    ) -> Result<Mesh, String> {
        Mesh::new(positions, triangles)?.with_uvs(uvs)
    }

    /// Cambia las UV, que van por triángulo.
    pub fn with_uvs(mut self, uvs: Vec<[Uv; 3]>) -> Result<Mesh, String> {
        if uvs.len() != self.triangles.len() {
            return Err("el número de UV no corresponde a la malla".into());
        }
        if uvs.as_flattened().as_flattened().iter().any(|c| !c.is_finite()) {
            return Err("hay UV no finitas".into());
        }
        self.uvs = Some(uvs.into());
        Ok(self)
    }

    pub fn from_faces(positions: Vec<Vec3>, faces: Faces) -> Result<Mesh, String> {
        Mesh::from_mapped_faces(positions, faces, &[])
    }

    /// `corners` son las UV de las esquinas de todas las caras, seguidas, o nada
    /// si la malla no tiene.
    pub fn from_mapped_faces(positions: Vec<Vec3>, faces: Faces, corners: &[Uv]) -> Result<Mesh, String> {
        let input = Input {
            positions: Vec3::arrays(&positions),
            corners: faces.corners(),
            ends: faces.ends(),
            uvs: corners,
            ..Default::default()
        };
        let output = native::run(&input)?;
        Ok(Mesh::finished(&output, positions, faces))
    }

    /// Con los triángulos, las UV y la caja que ha calculado el núcleo.
    fn finished(output: &Output, positions: Vec<Vec3>, faces: Faces) -> Mesh {
        let triangles = output.triangles().to_vec();
        let uvs = output.triangle_uvs();
        Mesh {
            bounds: bounds(output, &positions),
            faces: (triangles.len() != faces.len()).then_some(faces),
            uvs: (!uvs.is_empty()).then(|| uvs.to_vec().into()),
            positions,
            triangles: triangles.into(),
            smooth: Smooth::default(),
        }
    }

    /// La misma malla con los vértices en otro sitio; lo demás se comparte.
    fn placed(&self, positions: Vec<Vec3>, output: &Output) -> Mesh {
        let (faces, uvs) = (self.faces.clone(), self.uvs.clone());
        Mesh { bounds: bounds(output, &positions), triangles: self.triangles.clone(), positions, faces, uvs, smooth: Smooth::default() }
    }

    /// Malla nueva que devuelve una operación.
    fn from_native(output: &Output) -> Mesh {
        let faces = Faces::from_native(output.corners(), output.ends());
        Mesh::finished(output, Vec3::list(output.positions()), faces)
    }

    /// Los datos de la malla para una operación; `corners` son sus UV por esquina.
    fn input<'a>(&'a self, op: Op, corners: &'a [Uv]) -> Input<'a> {
        let faces = self.faces.as_ref();
        Input {
            op,
            positions: Vec3::arrays(&self.positions),
            corners: faces.map_or(self.triangles.as_flattened(), Faces::corners),
            ends: faces.map_or(&[], Faces::ends),
            uvs: corners,
            ..Default::default()
        }
    }

    /// La misma malla con cada triángulo como una cara y sin UV.
    pub fn as_triangles(&self) -> Mesh {
        Mesh { positions: self.positions.clone(), triangles: self.triangles.clone(), faces: None, uvs: None, bounds: self.bounds, smooth: Smooth::default() }
    }

    /// UV por triángulo, si las hay.
    pub fn uvs(&self) -> Option<&[[Uv; 3]]> {
        self.uvs.as_ref().map(|u| &u[..])
    }

    /// UV de cada esquina de cada cara, seguidas; vacío si no hay.
    pub fn corner_uvs(&self) -> Vec<Uv> {
        let Some(uvs) = &self.uvs else { return Vec::new() };
        if self.faces.is_none() {
            return uvs.as_flattened().to_vec();
        }
        let input = Input {
            list: self.triangles.as_flattened(),
            values: uvs.as_flattened().as_flattened(),
            ..self.input(Op::CornerUvs, &[])
        };
        native::run(&input).expect(VALID).uvs().to_vec()
    }

    /// U y V como función de la posición dentro de un triángulo: tres factores y
    /// un término cada una. `None` si no hay UV o el triángulo no tiene área.
    pub fn uv_plane(&self, triangle: usize) -> Option<[[f32; 4]; 2]> {
        let corners = self.triangles[triangle].map(|v| self.positions[v as usize].to_array());
        native::uv_plane(&corners, &self.uvs()?[triangle])
    }

    /// Un nivel de subdivisión suave: Catmull-Clark si hay polígonos, o Loop si
    /// solo hay triángulos. En ambos, los bordes abiertos y las aristas con más
    /// de dos caras se tratan como curvas propias.
    pub fn subdivided(&self) -> Mesh {
        let corners = self.corner_uvs();
        Mesh::from_native(&native::run(&self.input(Op::Subdivide, &corners)).expect(VALID))
    }

    /// Las mismas caras con los vértices en otro sitio.
    pub fn with_positions(&self, positions: Vec<Vec3>) -> Result<Mesh, String> {
        if positions.len() != self.positions.len() {
            return Err("el número de vértices no corresponde a la malla".into());
        }
        let bounds = native::extent(Vec3::arrays(&positions))
            .map_err(|i| format!("el vértice {i} no es finito"))?
            .map(|(lo, hi)| (Vec3::from_array(lo), Vec3::from_array(hi)));
        let (triangles, faces) = (self.triangles.clone(), self.faces.clone());
        Ok(Mesh { positions, triangles, faces, uvs: self.uvs.clone(), bounds, smooth: Smooth::default() })
    }

    pub fn positions(&self) -> &[Vec3] {
        &self.positions
    }

    pub fn triangles(&self) -> &[[u32; 3]] {
        &self.triangles
    }

    /// Polígonos, o `None` si cada triángulo es una cara.
    pub fn polygons(&self) -> Option<&Faces> {
        self.faces.as_ref()
    }

    pub fn face_count(&self) -> usize {
        self.faces.as_ref().map_or(self.triangles.len(), Faces::len)
    }

    /// Memoria aproximada de los datos, sin los que comparte con otra malla.
    pub fn bytes(&self, other: Option<&Mesh>) -> usize {
        let old = |own: bool, size: usize| if own { 0 } else { size };
        let same = other.is_some_and(|o| Arc::ptr_eq(&o.triangles, &self.triangles));
        let triangles = old(same, self.triangles.len() * 12);
        let faces = self.faces.as_ref().map_or(0, |f| {
            let same = other.and_then(|o| o.faces.as_ref()).is_some_and(|o| o.shares(f));
            old(same, (f.corners().len() + f.len()) * 4)
        });
        let uvs = self.uvs.as_ref().map_or(0, |u| {
            let same = other.and_then(|o| o.uvs.as_ref()).is_some_and(|o| Arc::ptr_eq(o, u));
            old(same, u.len() * 24)
        });
        self.positions.len() * 12 + triangles + faces + uvs
    }

    /// Normales por vértice, ponderadas por el área de cada cara. Se calculan la primera vez
    /// que se piden.
    pub fn vertex_normals(&self) -> &[Vec3] {
        self.smooth.0.get_or_init(|| {
            let mut normals = vec![Vec3::ZERO; self.positions.len()];
            native::vertex_normals(Vec3::arrays(&self.positions), &self.triangles, Vec3::arrays_mut(&mut normals));
            normals
        })
    }

    /// Caja envolvente (mínimo, máximo), o `None` si no hay vértices.
    pub fn bounds(&self) -> Option<(Vec3, Vec3)> {
        self.bounds
    }
}

/// Las normales, si ya se han pedido. Salen de lo demás: no cuentan para saber si dos mallas
/// son iguales.
#[derive(Clone, Debug, Default)]
struct Smooth(OnceLock<Vec<Vec3>>);

impl PartialEq for Smooth {
    fn eq(&self, _: &Smooth) -> bool {
        true
    }
}

fn bounds(output: &Output, positions: &[Vec3]) -> Option<(Vec3, Vec3)> {
    let (lo, hi) = output.bounds();
    (!positions.is_empty()).then(|| (Vec3::from_array(lo), Vec3::from_array(hi)))
}

#[cfg(test)]
mod tests {
    use crate::edit::tests::{assert_closed, volume};
    use crate::{EditMesh, Mesh, cube, plane};

    #[test]
    fn closed_meshes_stay_closed_and_shrink() {
        let quads = cube(2.0);
        let triangles = Mesh::new(quads.positions().to_vec(), quads.triangles().to_vec()).unwrap();
        for (mesh, faces) in [(quads, 6 * 16), (triangles, 12 * 16)] {
            let mesh = mesh.subdivided().subdivided();
            assert_eq!(mesh.face_count(), faces);
            assert_closed(&EditMesh::from(&mesh));
            let v = volume(&mesh);
            assert!(v > 2.0 && v < 6.0, "{v}");
        }
    }

    #[test]
    fn cube_corner_matches_the_formula() {
        // Con valencia 3: media de centros / 3 + 2 * media de medios / 3 = 5/9.
        let corner = cube(2.0).subdivided().positions()[7];
        assert!((corner.x - 5.0 / 9.0).abs() < 1e-5 && corner.x == corner.y && corner.y == corner.z);
    }

    #[test]
    fn open_border_stays_flat() {
        let mesh = plane(2.0).subdivided();
        assert_eq!((mesh.positions().len(), mesh.face_count()), (9, 4));
        assert!(mesh.positions().iter().all(|p| p.y == 0.0));
    }

}
