//! Qué parte de la imagen toca cada cara de la malla que se edita.

use super::Editor;
use crate::modeling::MAX_FACES;
use crate::project;
use edilpir_geometry::{EditMesh, Unwrap, Uv};
use edilpir_scene::{Object, ObjectId, Pattern};
use std::sync::Arc;

/// Con más líneas el mapa no se entendería, y tardaría en dibujarse.
const MAX_LINES: usize = 20_000;


pub(super) fn bounds(mesh: &EditMesh, faces: &[usize]) -> (Uv, Uv) {
    let start = ([f32::INFINITY; 2], [f32::NEG_INFINITY; 2]);
    faces.iter().flat_map(|&f| mesh.face_uvs(f)).fold(start, |(lo, hi), uv| {
        ([0, 1].map(|i| uv[i].min(lo[i])), [0, 1].map(|i| uv[i].max(hi[i])))
    })
}

/// Los lados de unas caras en la imagen, hasta los que se pueden distinguir.
pub(super) fn outlines(mesh: &EditMesh, faces: &[usize]) -> Vec<[Uv; 2]> {
    let sides = faces.iter().flat_map(|&f| {
        let uvs = mesh.face_uvs(f);
        uvs.iter().zip(uvs.iter().cycle().skip(1))
    });
    sides.take(MAX_LINES).map(|(&a, &b)| [a, b]).collect()
}

/// A dónde lleva el panel un trozo de la imagen. Lo escribe el núcleo.
#[repr(C)]
pub(super) struct Placing {
    /// Ancho de la imagen entre su alto.
    aspect: f32,
    from: Uv,
    to: Uv,
    stretch: Uv,
    degrees: f32,
}

pub(super) fn place(mesh: &mut EditMesh, faces: &[usize], p: &Placing) {
    // Se gira con la proporción de la imagen, para no torcerla.
    let (sin, cos) = p.degrees.to_radians().sin_cos();
    each(mesh, faces, |uv| {
        let x = (uv[0] - p.from[0]) * p.stretch[0] * p.aspect;
        let y = (uv[1] - p.from[1]) * p.stretch[1];
        [p.to[0] + (x * cos - y * sin) / p.aspect, p.to[1] + x * sin + y * cos]
    });
}

fn each(mesh: &mut EditMesh, faces: &[usize], change: impl Fn(Uv) -> Uv) {
    for &f in faces {
        mesh.face_uvs_mut(f).iter_mut().for_each(|uv| *uv = change(*uv));
    }
}

/// Lleva las caras a ocupar la imagen, sin deformarlas.
pub(super) fn fit(mesh: &mut EditMesh, faces: &[usize]) {
    let (lo, hi) = bounds(mesh, faces);
    let size = (hi[0] - lo[0]).max(hi[1] - lo[1]);
    if size > 0.0 && size.is_finite() {
        each(mesh, faces, |uv| [0, 1].map(|i| (uv[i] - (lo[i] + hi[i]) * 0.5) / size + 0.5));
    }
}

/// Crea unas UV que dejan la imagen como se ve sin ellas.
fn create(mesh: &mut EditMesh, repeats: f32) {
    mesh.unwrap(&[], Unwrap::Box);
    let all: Vec<usize> = (0..mesh.faces.len()).collect();
    each(mesh, &all, |uv| uv.map(|c| (c - 0.5) * repeats + 0.5));
}

/// Coloca el dibujo de un objeto por UV; con `how`, repartiéndolas de nuevo.
pub(super) fn map_object(object: &mut Object, how: Option<Unwrap>) -> Result<(), String> {
    let missing = object.base().uvs().is_none();
    if missing || how.is_some() {
        if object.base().face_count() > MAX_FACES {
            return Err(format!("La malla tiene más de {MAX_FACES} caras: demasiadas para repartir la imagen"));
        }
        let mut mesh = EditMesh::from(&**object.base());
        if missing {
            create(&mut mesh, object.material.pattern_scale);
        }
        if let Some(how) = how {
            let all: Vec<usize> = (0..mesh.faces.len()).collect();
            mesh.unwrap(&all, how);
        }
        object.set_base(Arc::new(mesh.to_mesh()?))?;
        if missing {
            object.material.pattern_scale = 1.0;
        }
    }
    object.material.mapped = true;
    Ok(())
}

impl Editor {
    /// Cambia las UV de las caras elegidas de la malla que se edita, o de todas si no hay
    /// ninguna; un arrastre es un solo paso de historial.
    pub(super) fn edit_uvs(&mut self, change: impl FnOnce(&mut EditMesh, &[usize])) {
        let Some(edit) = &mut self.edit else { return };
        let mut mesh = edit.mesh.clone();
        change(&mut mesh, edit.faces_or_all());
        if mesh.uvs == edit.mesh.uvs {
            return;
        }
        let id = edit.id;
        match edit.replace(mesh) {
            Ok(mesh) => {
                self.begin_change();
                self.set_object_mesh(id, mesh);
                if let Some(object) = self.document.scene.get_mut(id) {
                    object.material.mapped = true;
                }
            }
            Err(error) => self.message = error,
        }
    }

    /// Crea las primeras de la malla que se edita.
    pub(super) fn create_uvs(&mut self, id: ObjectId) {
        let repeats = self.document.scene.get(id).map_or(1.0, |o| o.material.pattern_scale);
        self.edit_uvs(|mesh, _| create(mesh, repeats));
        if let Some(object) = self.document.scene.get_mut(id) {
            object.material.pattern_scale = 1.0;
        }
    }

    /// Pega la imagen a las caras tal como se ven ahora.
    pub(super) fn project_uvs(&mut self) {
        let Some((to_world, _)) = self.edited_transform() else { return };
        let camera = self.orbit.camera();
        let (w, h) = (self.area.w as f32, self.area.h as f32);
        let image = self.edit.as_ref().and_then(|e| self.document.scene.get(e.id));
        let image = image.filter(|o| o.material.pattern == Pattern::Image).and_then(|o| o.texture.as_ref());
        let aspect = image.map_or(1.0, |t| t.size().0 as f32 / t.size().1 as f32);
        self.edit_uvs(|mesh, faces| {
            mesh.project(faces, |p| {
                let at = project(&camera, to_world.point(p), w, h);
                at.map_or([f32::NAN; 2], |(x, y)| [x / h / aspect, -y / h])
            });
            fit(mesh, faces);
        });
    }
}
