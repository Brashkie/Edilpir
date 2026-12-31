//! Piezas compartidas por el editor (`edilpir`) y la consola (`edilpir-cli`).

pub mod dialogs;
mod editor;
pub mod film;
pub mod guests;
mod modeling;
pub mod montage;
pub mod package;
pub mod script;
mod orbit;
mod png;

pub use editor::{Editor, Request, Sequence, Slot};
pub use orbit::{Orbit, project};
pub use png::to_png;

use edilpir_geometry::{Mesh, cube, plane, sphere, torus};
use edilpir_kernels::tasks::Pool;
use edilpir_math::vec3;
use edilpir_raster::{Image, Instance, Stuff};
use edilpir_scene::{ObjectId, Pattern, Scene, Sky, Texture};
use std::collections::HashSet;
use std::path::Path;
use std::sync::{Arc, LazyLock};

pub fn is_project(path: &Path) -> bool {
    path.extension().is_some_and(|e| e.eq_ignore_ascii_case("edil"))
}

/// Los sonidos que se leen.
pub const SOUNDS: &[&str] = &["wav", "mp3", "flac", "m4a", "ogg", "opus"];

pub fn is_sound(path: &Path) -> bool {
    path.extension().and_then(|e| e.to_str()).is_some_and(|e| SOUNDS.iter().any(|k| e.eq_ignore_ascii_case(k)))
}

/// Los vídeos que se leen.
pub const FILMS: &[&str] = &["mp4", "mov", "m4v", "webm", "mkv", "avi"];

pub fn is_film(path: &Path) -> bool {
    path.extension().and_then(|e| e.to_str()).is_some_and(|e| FILMS.iter().any(|k| e.eq_ignore_ascii_case(k)))
}

pub fn is_image(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| ["png", "jpg", "jpeg"].iter().any(|k| e.eq_ignore_ascii_case(k)))
}

/// Escena vacía, con cielo realista.
pub fn new_scene() -> Scene {
    let mut scene = Scene::default();
    scene.world.sky = Sky::Air;
    scene
}

/// Abre un proyecto, o crea una escena con un modelo.
pub fn load_scene(path: &Path) -> Result<Scene, String> {
    if is_project(path) {
        return edilpir_scene::load(path);
    }
    let mut scene = edilpir_exchange::import(path)?.scene;
    scene.world = new_scene().world;
    Ok(scene)
}

pub fn file_name(path: &Path) -> String {
    path.file_stem().unwrap_or_default().to_string_lossy().into_owned()
}

pub fn save_png(path: &Path, image: &Image) -> Result<(), String> {
    std::fs::write(path, to_png(image)).map_err(|e| format!("{}: {e}", path.display()))
}

pub fn load_texture(path: &Path) -> Result<Texture, String> {
    let fail = |e: String| format!("{}: {e}", path.display());
    let bytes = std::fs::read(path).map_err(|e| fail(e.to_string()))?;
    Texture::new(&file_name(path), bytes).map_err(fail)
}

/// Escena que se muestra cuando no se abre ningún archivo.
pub fn demo_scene() -> Scene {
    let mut scene = new_scene();
    let floor = scene.add("Suelo", Arc::new(plane(7.5)), false);
    floor.material.color = [0.45, 0.45, 0.47];
    floor.material.roughness = 0.35;
    floor.material.pattern = Pattern::Checker;
    floor.material.second = [0.16, 0.16, 0.18];

    let ring = scene.add("Toro", Arc::new(torus(1.0, 0.42, 160, 80)), true);
    ring.transform.position = vec3(0.0, 0.42, 0.0);
    ring.material.color = [0.85, 0.28, 0.07];
    ring.material.roughness = 0.3;

    let ball = scene.add("Esfera", Arc::new(sphere(0.8, 96, 48)), true);
    ball.transform.position = vec3(-2.4, 0.8, 0.4);
    ball.material.color = [0.95, 0.78, 0.45];
    ball.material.metallic = 1.0;
    ball.material.roughness = 0.15;

    let block = scene.add("Cubo", Arc::new(cube(1.3)), false);
    block.transform.position = vec3(2.3, 0.65, -0.6);
    block.transform.rotation.y = 0.5;
    block.material.color = [0.08, 0.25, 0.65];

    let glass = scene.add("Bola de cristal", Arc::new(sphere(0.55, 96, 48)), true);
    glass.transform.position = vec3(-1.1, 0.55, 2.3);
    glass.material.color = [0.85, 0.97, 0.92];
    glass.material.glass = 1.0;
    glass.material.roughness = 0.0;

    let lamp = scene.add("Lámpara", Arc::new(sphere(0.3, 48, 24)), true);
    lamp.transform.position = vec3(0.9, 0.3, 2.0);
    lamp.material.color = [1.0, 0.75, 0.45];
    lamp.material.emission = 6.0;
    scene
}

/// Instancias para el rasterizador, en el orden de `scene.objects`. Las de los ocultos
/// están vacías.
pub fn instances<'a>(scene: &'a Scene, selected: &HashSet<ObjectId>, pool: &Pool) -> Vec<Instance<'a>> {
    static NOTHING: LazyLock<Mesh> = LazyLock::new(Mesh::default);
    let objects = &scene.objects[..];
    pool.collect(objects.len(), |i| {
        let o = &objects[i];
        Instance {
            mesh: if o.hidden { &NOTHING } else { &o.mesh },
            transform: o.transform.matrix(),
            color: o.average_color(),
            look: (o.material.pattern != Pattern::Plain || !o.nodes().is_empty() || o.maps.all().iter().any(|m| m.is_some())).then(|| edilpir_pathtrace::look(o)),
            selected: selected.contains(&o.id),
            highlighted: &[],
            smooth: o.smooth,
            stuff: {
                let average = o.average();
                let m = &o.material;
                Stuff { metallic: average.metallic, roughness: average.roughness, emission: m.emission.max(0.0), glass: average.glass, ior: m.ior.clamp(1.0, 4.0), maps: edilpir_pathtrace::maps(o), relief: m.relief }
            },
        }
    })
}
