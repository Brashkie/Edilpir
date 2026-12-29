//! Exportación de la animación: imágenes, un GIF o un vídeo.

use super::{BUDGET, Editor};
use crate::Orbit;
use crate::film::Film;
use edilpir_pathtrace::PathTracer;
use edilpir_raster::Image;
use edilpir_scene::{Linked, Scene, Simulation};
use edilpir_kernels::tasks::Pool;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

/// Trabaja con su propia copia: se puede seguir usando el editor.
pub struct Sequence {
    scene: Scene,
    physics: Option<Simulation>,
    linked: Linked,
    /// Como se ve el fotograma actual.
    seen: Scene,
    /// La escena ya está en el fotograma actual.
    posed: bool,
    orbit: Orbit,
    tracer: PathTracer,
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
        let film = Film::new(path, size, scene.timeline.fps)?;
        Ok(Sequence {
            scene: scene.clone(),
            physics: scene.is_physical().then(|| Simulation::new(scene, pool.clone())).transpose()?,
            linked: Linked::default(),
            seen: Scene::default(),
            posed: false,
            orbit,
            tracer: PathTracer::new(pool),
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
        if !self.ready {
            if !self.posed {
                let now = self.frame * self.film.step();
                let frame = now as f32;
                self.scene.pose(frame);
                if let Some(physics) = &mut self.physics {
                    while physics.frame() < now {
                        physics.advance()?;
                    }
                    physics.show(&mut self.scene);
                }
                if let Some(values) = self.scene.timeline.camera.at(frame) {
                    self.orbit.follow(values);
                }
                self.seen = self.scene.clone();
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
            self.tracer.set_view(self.orbit.camera(), self.size.0, self.size.1);
            self.ready = true;
        }
        self.tracer.advance(budget);
        if self.tracer.passes() < self.samples {
            return Ok(false);
        }
        self.tracer.resolve(true, 1.0, &mut self.image);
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
        self.strip.panel.format as usize % 3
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
