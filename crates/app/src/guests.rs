//! Lo que usan los nodos de la composición y no sale de la escena entera: algo del montaje, o la
//! silueta de un objeto.

use crate::instances;
use crate::montage::{Montage, Stage};
use edilpir_geometry::Mesh;
use edilpir_kernels::compose::{CLIP, wants};
use edilpir_kernels::render::Guest;
use edilpir_kernels::shader::Node;
use edilpir_kernels::tasks::Pool;
use edilpir_raster::{Camera, Image, MAX_SIZE, Options, Renderer};
use edilpir_scene::{ObjectId, Scene};
use std::collections::HashSet;
use std::sync::Arc;

/// Desde dónde y cómo se ve la escena.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Sight {
    pub frame: u32,
    pub camera: Camera,
    pub size: (usize, usize),
    pub stage: Stage,
    /// Muestras por píxel de una silueta, a lo ancho y a lo alto. Con 0 no se hacen: el
    /// trazador mide las suyas.
    pub fine: usize,
}

/// Lo que da `compose::wants`.
type Wanted = (u32, u32, u32);

#[derive(Default)]
pub struct Guests {
    montage: Montage,
    renderer: Option<Renderer>,
    /// De qué son las de ahora.
    last: Option<(Scene, Sight, Vec<Wanted>)>,
    list: Vec<Guest>,
    problem: Option<String>,
}

impl Guests {
    pub fn list(&self) -> &[Guest] {
        &self.list
    }

    /// Lo que no se ha podido preparar la última vez.
    pub fn problem(&self) -> Option<&str> {
        self.problem.as_deref()
    }

    /// Prepara las que usan `nodes`. Devuelve si han cambiado.
    pub fn update(&mut self, scene: &Scene, nodes: &[Node], sight: Sight, pool: &Arc<Pool>) -> bool {
        let mut wanted: Vec<_> = nodes.iter().filter_map(wants).filter(|w| w.0 == CLIP || sight.fine > 0).collect();
        wanted.sort_unstable();
        wanted.dedup();
        if wanted.is_empty() {
            let had = !self.list.is_empty();
            *self = Guests::default();
            return had;
        }
        if self.last.as_ref().is_some_and(|(s, at, w)| *at == sight && *w == wanted && s == scene) {
            return false;
        }
        self.problem = None;
        self.montage.start();
        self.list.clear();
        for &of in &wanted {
            let pixels = if of.0 == CLIP {
                self.montage.alone(&scene.timeline, of.2 as usize - 1, sight.frame, sight.stage, sight.size, pool)
            } else {
                Ok(self.outline(scene, ObjectId(of.2 - 1), of.1 == 1, &sight, pool))
            };
            match pixels {
                Ok(Some(pixels)) => self.list.push(Guest::new(of, sight.size, pixels)),
                Ok(None) => {}
                Err(error) => self.problem = Some(error),
            }
        }
        self.montage.finish(&scene.timeline);
        self.last = Some((scene.clone(), sight, wanted));
        true
    }

    /// Qué parte de cada píxel ocupa un objeto, con su pelo, sus copias y sus partículas. Entero,
    /// aunque algo lo tape, o solo lo que se ve.
    fn outline(&mut self, scene: &Scene, id: ObjectId, whole: bool, sight: &Sight, pool: &Arc<Pool>) -> Option<Vec<u32>> {
        let (w, h) = sight.size;
        let own: Vec<bool> = scene.objects.iter().map(|o| o.id.owner() == id).collect();
        if !own.contains(&true) || w * h == 0 {
            return None;
        }
        let fine = sight.fine.min(MAX_SIZE / w.max(h)).max(1);
        let mut list = instances(scene, &HashSet::new(), pool);
        let nothing = Mesh::default();
        if whole {
            list.iter_mut().zip(&own).filter(|(_, own)| !**own).for_each(|(i, _)| i.mesh = &nothing);
        }
        list.iter_mut().for_each(|i| i.look = None);
        let mut ids = Image::new(w * fine, h * fine);
        let renderer = self.renderer.get_or_insert_with(|| Renderer::new(pool.clone()));
        renderer.render(&list, &sight.camera, Options { ids: true, ..Default::default() }, &mut ids);
        let rows = pool.collect(h, |y| {
            let mut row = vec![0u32; w];
            for line in ids.pixels()[y * fine * w * fine..].chunks_exact(w * fine).take(fine) {
                for (out, part) in row.iter_mut().zip(line.chunks_exact(fine)) {
                    *out += part.iter().filter(|&&p| p > 0 && own[p as usize - 1]).count() as u32;
                }
            }
            let all = (fine * fine) as u32;
            row.iter_mut().for_each(|p| *p = ((*p * 255 + all / 2) / all) << 24 | 0xFF_FFFF);
            row
        });
        Some(rows.concat())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Orbit;
    use edilpir_geometry::cube;
    use edilpir_math::vec3;
    use edilpir_scene::Clip;

    fn node(op: u32, mode: u32, which: f32) -> Node {
        let mut values = [0.0; 12];
        values[0] = which;
        Node { op, mode, links: [u32::MAX; 6], values, at: [0.0; 2] }
    }

    #[test]
    fn objects_and_clips_are_told_apart() {
        let pool = Arc::new(Pool::new(4));
        let mut scene = Scene::default();
        let far = scene.add("Lejos", Arc::new(cube(1.0)), false).id;
        let camera = Orbit::framing(Scene::bounds(&scene.objects)).camera();
        // Tapa la mitad del otro, o más.
        let near = scene.add("Cerca", Arc::new(cube(0.4)), false);
        near.transform.position = vec3(camera.eye.x * 0.5, camera.eye.y * 0.5, camera.eye.z * 0.5);
        let near = near.id;
        let mut clip = Clip::card([1.0, 0.5, 0.0], 0, 10);
        (clip.size, clip.opacity, clip.blend) = (0.5, 0.5, 4);
        scene.add_clip(clip).unwrap();
        let sight = Sight { frame: 3, camera, size: (80, 60), stage: Stage::whole((80, 60)), fine: 3 };
        let number = |id: ObjectId| id.0 as f32 + 1.0;
        let nodes = [node(20, 0, number(far)), node(20, 1, number(far)), node(20, 0, number(near)), node(19, 0, 1.0), node(19, 1, 1.0), node(19, 0, 9.0), node(20, 0, 77.0), node(20, 0, 0.0)];
        let mut guests = Guests::default();
        assert!(guests.update(&scene, &nodes, sight, &pool) && !guests.update(&scene, &nodes, sight, &pool));
        assert_eq!(guests.list().len(), 4);
        let cover = |of| guests.list().iter().find(|g| g.of == of).unwrap().pixels().iter().map(|p| (p >> 24) as u64).sum::<u64>() / 255;
        let (seen, whole, front) = (cover((20, 0, far.0 + 1)), cover((20, 1, far.0 + 1)), cover((20, 0, near.0 + 1)));
        assert!(seen > 50 && front > 50 && whole > seen, "{seen} {whole} {front}");
        // Los bordes se ven a medias.
        let edges = guests.list().iter().filter(|g| g.of.0 == 20).all(|g| g.pixels().iter().any(|p| (1..255).contains(&(p >> 24))));
        assert!(edges);
        let card = guests.list().iter().find(|g| g.of.0 == 19).unwrap().pixels();
        let (alpha, color) = (card[30 * 80 + 40] >> 24, card[30 * 80 + 40]);
        assert!(alpha.abs_diff(128) <= 1 && (color >> 16 & 255) >= 254 && (color & 255) == 0, "{color:08x}");
        assert_eq!((card[0] >> 24, card.iter().filter(|p| **p >> 24 > 0).count()), (0, 40 * 30));
        // Fuera de su rato no está, y sin nodos no queda nada.
        assert!(guests.update(&scene, &nodes, Sight { frame: 20, ..sight }, &pool) && guests.list().len() == 3);
        assert!(guests.update(&scene, &[], sight, &pool) && guests.list().is_empty() && guests.problem().is_none());
    }
}
