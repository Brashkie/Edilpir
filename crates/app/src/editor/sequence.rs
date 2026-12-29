//! Exportación de la animación: una imagen por fotograma.

use super::{BUDGET, Editor};
use crate::{Orbit, save_png};
use edilpir_pathtrace::PathTracer;
use edilpir_raster::Image;
use edilpir_scene::{Linked, Scene, Simulation};
use edilpir_kernels::tasks::Pool;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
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
    folder: PathBuf,
    name: String,
    size: (usize, usize),
    samples: u32,
    frame: u32,
    /// El fotograma actual ya está cargado.
    ready: bool,
}

impl Sequence {
    /// Las imágenes van a una carpeta nueva llamada como `path`.
    pub fn new(
        scene: &Scene,
        orbit: Orbit,
        pool: Arc<Pool>,
        path: &Path,
        size: (usize, usize),
        samples: u32,
    ) -> Result<Sequence, String> {
        let name = crate::file_name(path);
        let mut folders = std::iter::once(name.clone()).chain((2..1000).map(|n| format!("{name} {n}")));
        let folder = loop {
            let folder = path.with_file_name(folders.next().ok_or("Ya hay demasiadas carpetas con ese nombre")?);
            match std::fs::create_dir(&folder) {
                Ok(()) => break folder,
                // Nunca se escribe donde ya hay algo.
                Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
                Err(e) => return Err(format!("{}: {e}", folder.display())),
            }
        };
        Ok(Sequence {
            scene: scene.clone(),
            physics: scene.is_physical().then(|| Simulation::new(scene, pool.clone())).transpose()?,
            linked: Linked::default(),
            seen: Scene::default(),
            posed: false,
            orbit,
            tracer: PathTracer::new(pool),
            image: Image::default(),
            folder,
            name,
            size,
            samples: samples.max(1),
            frame: 0,
            ready: false,
        })
    }

    pub fn folder(&self) -> &Path {
        &self.folder
    }

    /// Fotograma en el que está, que es también cuántos ha terminado.
    pub fn frame(&self) -> u32 {
        self.frame
    }

    pub fn count(&self) -> u32 {
        self.scene.timeline.end + 1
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
                let frame = self.frame as f32;
                self.scene.pose(frame);
                if let Some(physics) = &mut self.physics {
                    while physics.frame() < self.frame {
                        physics.advance()?;
                    }
                    physics.show(&mut self.scene);
                }
                if let Some(values) = self.scene.timeline.camera.at(frame) {
                    self.orbit.follow(values);
                }
                self.seen = self.scene.clone();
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
        save_png(&self.folder.join(format!("{}_{:04}.png", self.name, self.frame)), &self.image)?;
        (self.frame, self.ready, self.posed) = (self.frame + 1, false, false);
        Ok(self.frame >= self.count())
    }
}

impl Editor {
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
            self.message = format!("Cancelado. Imágenes hechas: {}, en {}", s.frame(), s.folder().display());
        }
    }

    /// Devuelve si queda trabajo.
    pub(super) fn advance_sequence(&mut self) -> bool {
        let Some(sequence) = &mut self.sequence else { return false };
        match sequence.advance(BUDGET) {
            Ok(false) => return true,
            Ok(true) => {
                self.message = format!("Imágenes guardadas: {}, en {}", sequence.count(), sequence.folder().display());
            }
            Err(error) => self.message = error,
        }
        self.sequence = None;
        false
    }
}
