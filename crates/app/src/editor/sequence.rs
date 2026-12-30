//! Exportación de la animación: imágenes, un GIF o un vídeo.

use super::{BUDGET, Editor};
use crate::Orbit;
use crate::film::Film;
use crate::guests::{Guests, Sight};
use crate::montage::{Montage, Stage};
use edilpir_pathtrace::PathTracer;
use edilpir_raster::Image;
use edilpir_scene::{Linked, Scene, Simulation};
use edilpir_kernels::render::Steps;
use edilpir_kernels::tasks::Pool;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

/// Trabaja con su propia copia: se puede seguir usando el editor.
pub struct Sequence {
    scene: Scene,
    montage: Montage,
    guests: Guests,
    physics: Option<Simulation>,
    linked: Linked,
    /// Como se ve el fotograma actual.
    seen: Scene,
    /// La escena ya está en el fotograma actual.
    posed: bool,
    orbit: Orbit,
    tracer: PathTracer,
    pool: Arc<Pool>,
    image: Image,
    film: Film,
    size: (usize, usize),
    samples: u32,
    frame: u32,
    /// El fotograma actual ya está cargado.
    ready: bool,
}

impl Sequence {
    /// Lo que se escribe depende de cómo acabe `path`: véase `Film`.
    pub fn new(
        scene: &Scene,
        orbit: Orbit,
        pool: Arc<Pool>,
        path: &Path,
        size: (usize, usize),
        samples: u32,
    ) -> Result<Sequence, String> {
        let sound = if scene.timeline.has_sound() { scene.timeline.mixed(0) } else { Vec::new() };
        let film = Film::new(path, size, scene.timeline.fps, sound)?;
        Ok(Sequence {
            scene: scene.clone(),
            montage: Montage::default(),
            guests: Guests::default(),
            physics: scene.is_physical().then(|| Simulation::new(scene, pool.clone())).transpose()?,
            linked: Linked::default(),
            seen: Scene::default(),
            posed: false,
            orbit,
            tracer: PathTracer::new(pool.clone()),
            pool,
            image: Image::default(),
            film,
            size,
            samples: samples.max(1),
            frame: 0,
            ready: false,
        })
    }

    pub fn film(&self) -> &Film {
        &self.film
    }

    /// Fotograma en el que está, que es también cuántos ha terminado.
    pub fn frame(&self) -> u32 {
        self.frame
    }

    pub fn count(&self) -> u32 {
        self.scene.timeline.end / self.film.step() + 1
    }

    /// De 0 a 1.
    pub fn progress(&self) -> f32 {
        let part = if self.ready { self.tracer.passes() as f32 / self.samples as f32 } else { 0.0 };
        (self.frame as f32 + part.min(1.0)) / self.count() as f32
    }

    /// Trabaja durante `budget`. Devuelve si ha terminado con todo.
    pub fn advance(&mut self, budget: Duration) -> Result<bool, String> {
        if self.frame >= self.count() {
            return Ok(true);
        }
        let frame = self.frame * self.film.step();
        if !self.ready && self.montage.hides(&self.scene.timeline, frame, self.size) {
            // Algo lo tapa todo: la escena no se va a ver.
            self.image.resize(self.size.0, self.size.1);
            return self.write(frame);
        }
        if !self.ready {
            if !self.posed {
                let now = self.frame * self.film.step();
                let frame = now as f32;
                // Siempre desde la original: lo simulado de un fotograma no vale para el siguiente.
                self.seen = self.scene.clone();
                self.seen.pose(frame);
                if let Some(physics) = &mut self.physics {
                    while physics.frame() < now {
                        physics.advance()?;
                    }
                    physics.show(&mut self.seen);
                }
                if let Some(values) = self.scene.timeline.camera.at(frame) {
                    self.orbit.follow(values);
                }
                self.linked.go_to(frame);
                self.linked.resolve(&mut self.seen, None);
                if let Some(error) = self.linked.problem() {
                    return Err(error.to_owned());
                }
                self.posed = true;
            }
            if !self.tracer.prepare(&self.seen) {
                std::thread::sleep(budget.min(Duration::from_millis(10)));
                return Ok(false);
            }
            self.tracer.set_scene(&self.seen);
            let nodes = self.scene.timeline.steps_at(frame as f32);
            let camera = self.orbit.camera();
            let sight = Sight { frame, camera, size: self.size, stage: Stage::whole(self.size), fine: 0 };
            self.guests.update(&self.seen, &nodes, sight, &self.pool);
            if let Some(problem) = self.guests.problem() {
                return Err(problem.to_owned());
            }
            self.tracer.set_steps(Steps { nodes: &nodes, frame, guests: self.guests.list() });
            self.tracer.set_view(camera, self.size.0, self.size.1);
            self.ready = true;
        }
        self.tracer.advance(budget);
        if self.tracer.passes() < self.samples {
            return Ok(false);
        }
        self.tracer.resolve(true, 1.0, &mut self.image);
        self.write(frame)
    }

    /// Pone el montaje encima del fotograma y lo guarda. Devuelve si era el último.
    fn write(&mut self, frame: u32) -> Result<bool, String> {
        let stage = Stage::whole(self.size);
        self.montage.draw(&self.scene.timeline, frame, stage, self.tracer.pool(), &mut self.image);
        if let Some(problem) = self.montage.problem() {
            return Err(problem.to_owned());
        }
        self.film.add(&self.image)?;
        (self.frame, self.ready, self.posed) = (self.frame + 1, false, false);
        let done = self.frame >= self.count();
        if done {
            self.film.finish()?;
        }
        Ok(done)
    }
}

impl Editor {
    /// En qué se ha pedido exportar la animación: imágenes, AVI o GIF.
    pub fn film_format(&self) -> usize {
        self.strip.panel.format as usize % 4
    }

    /// Empieza a exportar la animación. `draw` va avanzando.
    pub fn export_sequence(&mut self, path: &Path) {
        self.finish_modal(true);
        let (size, samples) = (self.strip.size(), self.strip.panel.samples);
        let new = Sequence::new(&self.document.scene, *self.main_orbit(), self.pool.clone(), path, size, samples);
        match new {
            Ok(sequence) => {
                self.strip.stop();
                self.message.clear();
                self.sequence = Some(sequence);
            }
            Err(error) => self.message = error,
        }
    }

    pub(super) fn cancel_sequence(&mut self) {
        if let Some(s) = self.sequence.take() {
            self.message = if s.film().is_whole() {
                "Cancelado, sin escribir nada".into()
            } else {
                format!("Cancelado. Imágenes hechas: {}, en {}", s.frame(), s.film().place().display())
            };
        }
    }

    /// Devuelve si queda trabajo.
    pub(super) fn advance_sequence(&mut self) -> bool {
        let Some(sequence) = &mut self.sequence else { return false };
        match sequence.advance(BUDGET) {
            Ok(false) => return true,
            Ok(true) => {
                self.message = format!("Fotogramas guardados: {}, en {}", sequence.count(), sequence.film().place().display());
            }
            Err(error) => self.message = error,
        }
        self.sequence = None;
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::{cube, plane};
    use edilpir_math::vec3;
    use edilpir_scene::{Clones, Physics, PhysicsKind};

    #[test]
    fn simulated_clones_and_liquids_move_in_every_exported_frame() {
        let mut scene = Scene::default();
        scene.timeline.end = 8;
        scene.add("Suelo", Arc::new(plane(9.0)), false).physics = Physics::new(PhysicsKind::Wall);
        let o = scene.add("Dado", Arc::new(cube(0.3)), false);
        o.transform.position = vec3(0.0, 2.0, 0.0);
        o.physics = Physics::new(PhysicsKind::Solid);
        o.set_clones(Some(Clones { counts: [2, 1, 2], ..Clones::default() }));
        let id = o.id;
        let o = scene.add("Agua", Arc::new(cube(0.6)), false);
        o.transform.position = vec3(3.0, 2.0, 0.0);
        o.physics = Physics { gap: 0.1, ..Physics::new(PhysicsKind::Liquid) };
        let water = o.id;
        let path = std::env::temp_dir().join(format!("edilpir-copias-{}.gif", std::process::id()));
        let mut film = Sequence::new(&scene, Orbit::framing(None), Arc::new(Pool::new(4)), &path, (32, 18), 1).unwrap();
        // Altura de una copia y del punto más bajo del agua en cada fotograma.
        let (mut heights, mut last) = (Vec::new(), None);
        loop {
            let done = film.advance(Duration::from_secs(5)).unwrap();
            let copies: Vec<f32> = film.seen.objects.iter().filter(|o| o.id == id.copy()).map(|o| o.transform.position.y).collect();
            assert_eq!(copies.len(), 4);
            let o = film.seen.get(water).unwrap();
            let low = o.mesh.positions().iter().map(|p| o.transform.matrix().point(*p).y).fold(9.0, f32::min);
            if last != Some(film.frame) {
                last = Some(film.frame);
                heights.push((copies[0], low));
            }
            if done {
                break;
            }
        }
        std::fs::remove_file(&path).unwrap();
        assert_eq!(heights.len(), 9);
        assert!(heights.windows(2).skip(1).all(|w| w[1].0 < w[0].0 && w[1].1 < w[0].1), "{heights:?}");
    }
}
