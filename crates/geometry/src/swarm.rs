//! La malla de las partículas que salen de otra.

use crate::Mesh;
use edilpir_kernels::hair::Plan;
use edilpir_kernels::swarm::{self, Barrier, Forces, Place, Swarm};
use edilpir_math::Vec3;
use std::sync::Arc;

impl Mesh {
    /// Lo que hace falta para que las partículas choquen con ella. `None` si no se puede.
    pub fn barrier(&self) -> Option<Barrier> {
        Barrier::new(self.surface())
    }

    #[allow(clippy::too_many_arguments)] // cada uno es una cosa distinta
    /// Las partículas de `alive`, cada una con la forma de `shape`, que mide 1 y está
    /// centrada. `plan` se ha repartido por esta malla. Lo demás, como en `swarm::show`.
    pub fn swarm(
        &self,
        swarm: &Swarm,
        alive: &[u32],
        plan: &Plan,
        places: (&[Place], f32),
        forces: &Forces,
        shape: &Mesh,
        walls: &[(&Barrier, &[Place])],
    ) -> Result<Mesh, String> {
        let (points, triangles, uvs) =
            swarm::show(swarm, alive, (self.surface(), plan), places, forces, (shape.surface(), shape.uvs()), walls);
        Mesh::grown(points, triangles, uvs)
    }

    /// Una malla recién hecha en el núcleo, con los índices bien.
    pub(crate) fn grown(points: Vec<[f32; 3]>, triangles: Vec<[u32; 3]>, uvs: Vec<[[f32; 2]; 3]>) -> Result<Mesh, String> {
        let bare = Mesh { triangles: Arc::new(triangles), uvs: Some(uvs.into()), ..Mesh::default() };
        // Con los vértices del tamaño justo, comprueba que sean finitos y mide la caja.
        Mesh { positions: vec![Vec3::ZERO; points.len()], ..bare }.with_positions(Vec3::list(&points))
    }
}
