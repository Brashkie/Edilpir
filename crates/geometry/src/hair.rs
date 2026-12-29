//! La malla del pelo que sale de otra.

use crate::Mesh;
use edilpir_kernels::hair::{self, Guide, Hair, Plan, Surface, Trail};
use edilpir_math::Vec3;

impl Mesh {
    pub(crate) fn surface(&self) -> Surface<'_> {
        Surface { positions: Vec3::arrays(&self.positions), triangles: &self.triangles }
    }

    /// Dónde sale cada pelo; con `allowed`, solo en esos triángulos.
    pub fn plan_hair(&self, hair: &Hair, allowed: Option<&[bool]>) -> Plan {
        Plan::new(hair, self.surface(), allowed)
    }

    /// Unos cuantos sitios repartidos por igual.
    pub fn plan_places(&self, count: u32) -> Plan {
        Plan::even(self.surface(), count)
    }

    /// Una guía de peinado donde nacería cada pelo de `plan`, que se ha repartido por esta
    /// malla, y peinadas como las de antes.
    pub fn hair_guides(&self, plan: &Plan, old: &[Guide]) -> Vec<Guide> {
        plan.guides(self.surface(), old)
    }

    /// Hace crecer el pelo de `plan`, que se ha repartido por `rest`: esta malla en reposo,
    /// con los mismos triángulos; de cada `stride` pelos, uno. `down` es hacia dónde pesa,
    /// y `trail`, por dónde ha ido.
    pub fn hair(
        &self,
        (hair, guides): (&Hair, &[Guide]),
        (plan, stride): (&Plan, usize),
        rest: &Mesh,
        down: Vec3,
        trail: &Trail,
    ) -> Result<Mesh, String> {
        let normals = self.vertex_normals();
        let normals = Vec3::arrays(&normals);
        let (points, triangles, uvs) =
            hair::grow((hair, guides), (plan, stride), self.surface(), normals, rest.surface(), down.to_array(), trail);
        Mesh::grown(points, triangles, uvs)
    }
}
