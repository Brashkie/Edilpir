//! Path tracer progresivo por CPU.
//!
//! Este módulo prepara los datos, reparte el trabajo y acumula muestras. El
//! trazado (Zig) y el filtrado (C) están en `edilpir-kernels`.
//!
//! Hay dos niveles de BVH: el de cada malla se construye una vez y se conserva;
//! al mover un objeto solo se rehace el pequeño árbol de instancias.

use edilpir_geometry::Mesh;
use edilpir_kernels::{self as kernels, sky, Kernels, Pixel, bvh::Bvh};
use edilpir_math::Vec3;
use edilpir_raster::{Camera, Image, Look, Paint};
use edilpir_scene::{Object, Pattern, Scene, Sky, Texture};
use edilpir_kernels::tasks::Pool;
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, TryRecvError};
use std::time::{Duration, Instant};

const TILE: usize = 32;
const MAX_BOUNCES: u32 = 8;
/// Con cristales, porque atravesar uno gasta dos.
const MAX_GLASS_BOUNCES: u32 = 12;
/// Hasta este tamaño una malla se prepara en el acto: tarda pocos milisegundos.
const INSTANT_TRIANGLES: usize = 20_000;
const FILTER_PASSES: i32 = 5;
/// Los emisores con más triángulos no se muestrean directamente: solo iluminan
/// cuando un rayo da con ellos.
const MAX_LAMP_TRIANGLES: usize = 2_000_000;

/// Color y dibujo de un objeto, tal como se ven en el render y en la vista.
pub fn look(object: &Object) -> Look<'_> {
    let m = &object.material;
    let unit = |color: [f32; 3]| color.map(|c| c.clamp(0.0, 1.0));
    Look {
        paint: match (m.pattern, &object.texture) {
            (Pattern::Checker, _) => Paint::Checker,
            (Pattern::Noise, _) => Paint::Noise,
            (Pattern::Image, Some(texture)) => Paint::Image(&texture.levels),
            _ => Paint::Plain,
        },
        color: unit(m.color),
        second: unit(m.second),
        scale: m.pattern_scale,
        mapped: m.mapped && object.mesh.uvs().is_some(),
        average: unit(object.average_color()),
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct Light {
    sun_direction: [f32; 3],
    sun: [f32; 3],
    zenith: [f32; 3],
    horizon: [f32; 3],
    ground: [f32; 3],
}

/// Datos de una malla. `ffi` apunta a lo demás, que nunca se modifica.
struct MeshData {
    mesh: Arc<Mesh>,
    _bvh: Bvh,
    _normals: Vec<Vec3>,
    ffi: Box<kernels::Blas>,
}

// SAFETY: los punteros de `ffi` apuntan a datos inmutables del propio valor.
unsafe impl Send for MeshData {}
unsafe impl Sync for MeshData {}

impl MeshData {
    fn new(mesh: Arc<Mesh>, pool: &Pool) -> MeshData {
        let bvh = Bvh::of_mesh(Vec3::arrays(mesh.positions()), mesh.triangles(), pool);
        let normals = mesh.vertex_normals();
        let ffi = Box::new(kernels::Blas {
            nodes: bvh.nodes(),
            tris: bvh.packets(),
            indices: mesh.triangles().as_ptr(),
            normals: normals.as_ptr().cast(), // Vec3 es repr(C) con tres f32
            uvs: mesh.uvs().map_or(std::ptr::null(), <[_]>::as_ptr),
        });
        MeshData { mesh, _bvh: bvh, _normals: normals, ffi }
    }
}

/// Aviso, desde otro hilo, de que hay algo nuevo que mostrar.
pub type Waker = Arc<dyn Fn() + Send + Sync>;

pub struct PathTracer {
    pool: Arc<Pool>,
    kernels: &'static Kernels,
    /// Mallas que está preparando otro hilo; el canal se cierra al terminar.
    building: Option<Receiver<MeshData>>,
    waker: Option<Waker>,
    /// Por dirección de la malla, que `MeshData` mantiene viva.
    meshes: HashMap<*const Mesh, MeshData>,
    instances: Vec<kernels::Instance>,
    /// Mantiene vivas las imágenes a las que apuntan las instancias.
    textures: Vec<Arc<Texture>>,
    lamps: Vec<kernels::Lamp>,
    /// Tabla del cielo y con qué altura del sol y bruma se calculó.
    sky: Option<sky::Air>,
    /// La tabla, ya con la intensidad de la escena; vacía si es un degradado.
    sky_colors: Vec<[f32; 3]>,
    tlas: Bvh,
    light: Light,
    camera: Option<Camera>,
    width: usize,
    height: usize,
    pixels: Vec<Pixel>,
    /// Búferes del filtro, de 4 planos: luz, luz filtrada y guía.
    planes: [Vec<f32>; 3],
    /// Pasadas completas y siguiente baldosa de la pasada en curso.
    passes: u32,
    next_tile: usize,
}

struct Shared<T>(*mut T);
// SAFETY: cada tarea escribe en un rectángulo o grupo de filas distinto.
unsafe impl<T: Send> Sync for Shared<T> {}
impl<T> Shared<T> {
    fn get(&self) -> *mut T {
        self.0
    }
}

impl PathTracer {
    pub fn new(pool: Arc<Pool>) -> PathTracer {
        PathTracer::with_kernels(pool, kernels::best())
    }

    pub fn with_kernels(pool: Arc<Pool>, kernels: &'static Kernels) -> PathTracer {
        PathTracer {
            tlas: Bvh::of_boxes(&[], &pool),
            pool,
            kernels,
            building: None,
            waker: None,
            meshes: HashMap::new(),
            instances: Vec::new(),
            textures: Vec::new(),
            lamps: Vec::new(),
            sky: None,
            sky_colors: Vec::new(),
            light: Light {
                sun_direction: [0.0, 1.0, 0.0],
                sun: [0.0; 3],
                zenith: [0.0; 3],
                horizon: [0.0; 3],
                ground: [0.0; 3],
            },
            camera: None,
            width: 0,
            height: 0,
            pixels: Vec::new(),
            planes: Default::default(),
            passes: 0,
            next_tile: 0,
        }
    }

    pub fn level(&self) -> &'static str {
        self.kernels.name
    }

    /// Muestras por píxel terminadas.
    pub fn passes(&self) -> u32 {
        self.passes
    }

    pub fn set_waker(&mut self, waker: Waker) {
        self.waker = Some(waker);
    }

    /// Prepara las mallas de la escena sin bloquear. Devuelve true cuando
    /// `set_scene` puede cargarla en el acto; si no, avisará al terminar.
    pub fn prepare(&mut self, scene: &Scene) -> bool {
        while let Some(receiver) = &self.building {
            match receiver.try_recv() {
                Ok(data) => {
                    self.meshes.insert(Arc::as_ptr(&data.mesh), data);
                }
                Err(TryRecvError::Empty) => return false,
                Err(TryRecvError::Disconnected) => self.building = None,
            }
        }
        let mut seen = HashSet::new();
        let missing: Vec<Arc<Mesh>> = scene
            .objects
            .iter()
            .map(|o| &o.mesh)
            .filter(|m| !self.meshes.contains_key(&Arc::as_ptr(m)) && seen.insert(Arc::as_ptr(m)))
            .cloned()
            .collect();
        if missing.iter().map(|m| m.triangles().len()).sum::<usize>() <= INSTANT_TRIANGLES {
            return true;
        }
        let (sender, receiver) = mpsc::channel();
        self.building = Some(receiver);
        let (waker, pool) = (self.waker.clone(), self.pool.clone());
        std::thread::spawn(move || {
            for mesh in missing {
                if sender.send(MeshData::new(mesh, &pool)).is_err() {
                    return; // ya no hay quien lo use
                }
            }
            drop(sender); // antes de avisar, para que se vea terminado
            if let Some(wake) = waker {
                wake();
            }
        });
        false
    }

    /// Carga la escena y descarta lo acumulado. Prepara lo que falte.
    pub fn set_scene(&mut self, scene: &Scene) {
        let used: HashSet<_> = scene.objects.iter().map(|o| Arc::as_ptr(&o.mesh)).collect();
        self.meshes.retain(|mesh, _| used.contains(mesh));
        for object in &scene.objects {
            self.meshes
                .entry(Arc::as_ptr(&object.mesh))
                .or_insert_with(|| MeshData::new(object.mesh.clone(), &self.pool));
        }

        self.instances.clear();
        self.textures.clear();
        self.lamps.clear();
        let mut power = 0f64; // de las lámparas, sin escala
        let mut shares = Vec::new(); // lo que suman hasta cada triángulo
        let mut boxes = Vec::new();
        for object in &scene.objects {
            if object.hidden {
                continue;
            }
            // Un objeto aplastado hasta volumen cero no se puede invertir.
            let Some(inverse) = object.transform.matrix().inverse() else { continue };
            let Some((lo, hi)) = Scene::bounds([object]) else { continue };
            if object.mesh.triangles().is_empty() || !lo.is_finite() || !hi.is_finite() {
                continue;
            }
            boxes.push([lo.to_array(), hi.to_array()]);
            let data = &self.meshes[&Arc::as_ptr(&object.mesh)];
            let m = object.material;
            let image = object.texture.as_ref().filter(|_| m.pattern == Pattern::Image);
            self.textures.extend(image.cloned());
            let mut map = |texture: &Option<Arc<Texture>>| {
                let Some(texture) = texture else { return kernels::Map::NONE };
                self.textures.push(texture.clone());
                let (width, height, pixels) = &texture.levels[0];
                let (width, height) = (*width as u32, *height as u32);
                kernels::Map { texels: pixels.as_ptr(), width, height }
            };
            let [relief, rough_map, metal_map] = object.maps.all().map(&mut map);

            let brightness = m.emission.max(0.0) * luminance(object.average_color());
            let sampled = brightness > 0.0 && object.mesh.triangles().len() <= MAX_LAMP_TRIANGLES;
            if sampled {
                let matrix = object.transform.matrix();
                for (number, triangle) in (0..).zip(object.mesh.triangles()) {
                    let [a, b, c] = triangle.map(|i| matrix.point(object.mesh.positions()[i as usize]));
                    let (e1, e2) = (b - a, c - a);
                    let area = e1.cross(e2).length() * 0.5;
                    if area > 0.0 && area.is_finite() {
                        power += (area * brightness) as f64;
                        shares.push(power);
                        self.lamps.push(kernels::Lamp {
                            v0: a.to_array(),
                            e1: e1.to_array(),
                            e2: e2.to_array(),
                            until: 0,
                            instance: self.instances.len() as u32,
                            triangle: number,
                        });
                    }
                }
            }
            self.instances.push(kernels::Instance {
                blas: &*data.ffi,
                to_local: [inverse.x, inverse.y, inverse.z, inverse.t].map(Vec3::to_array),
                look: look(object).kernel(0),
                relief,
                rough_map,
                metal_map,
                relief_strength: m.relief,
                metallic: m.metallic.clamp(0.0, 1.0),
                roughness: m.roughness.clamp(0.0, 1.0),
                emission: m.emission.max(0.0),
                glass: m.glass.clamp(0.0, 1.0),
                ior: m.ior.clamp(1.0, 4.0),
                light_density: if sampled { brightness } else { 0.0 },
                smooth: object.smooth as u32,
            });
        }
        self.tlas = Bvh::of_boxes(&boxes, &self.pool);
        // En partes de 2^32: con menos precisión, en una lámpara de un millón de triángulos
        // unos brillarían más que otros.
        let scale = 1.0 / power;
        if (scale as f32) > 0.0 && (scale as f32).is_finite() {
            self.lamps.iter_mut().zip(&shares).for_each(|(l, s)| l.until = (s * scale * 4_294_967_296.0) as u32);
            self.instances.iter_mut().for_each(|i| i.light_density *= scale as f32);
        } else {
            self.lamps.clear();
            self.instances.iter_mut().for_each(|i| i.light_density = 0.0);
        }

        let world = scene.world;
        let tint = |rgb: [f32; 3], strength: f32| rgb.map(|c| c * strength.max(0.0));
        self.light = Light {
            sun_direction: world.sun_direction().to_array(),
            sun: tint([1.0, 0.93, 0.82], world.sun_strength),
            zenith: tint([0.28, 0.48, 0.95], world.sky_strength),
            horizon: tint([0.85, 0.92, 1.0], world.sky_strength),
            ground: tint([0.22, 0.21, 0.20], world.sky_strength),
        };
        self.sky_colors.clear();
        if world.sky == Sky::Air {
            let key = (world.sun_elevation, world.haze);
            let sky = match self.sky.take() {
                Some(sky) if sky.key == key => sky,
                last => sky::Air::new(world.sun_elevation, world.haze, last, &self.pool),
            };
            // Con el sol alto queda tan claro como el degradado.
            let strength = world.sky_strength.max(0.0) * 14.0;
            self.sky_colors.extend(sky.colors.iter().map(|c| c.map(|v| v * strength)));
            let share = 1.0 / sky.colors.len() as f32;
            let mean = self.sky_colors.iter().fold([0.0; 3], |s, c| {
                [0, 1, 2].map(|i| s[i] + c[i] * share)
            });
            let light = [0, 1, 2].map(|i| world.sun_strength.max(0.0) * 1.25 * sky.sun[i]);
            (self.light.sun, self.light.horizon) = (light, mean);
            // El suelo que rodea la escena refleja una parte de lo que recibe.
            let height = world.sun_direction().y.max(0.0);
            self.light.ground =
                [0, 1, 2].map(|i| 0.25 * (mean[i] + light[i] * height / std::f32::consts::PI));
            self.sky = Some(sky);
        }
        self.restart();
    }

    /// Cambia la vista y descarta lo acumulado.
    pub fn set_view(&mut self, camera: Camera, width: usize, height: usize) {
        self.camera = Some(camera);
        (self.width, self.height) = (width, height);
        self.restart();
    }

    fn restart(&mut self) {
        self.pixels.clear();
        self.pixels.resize(self.width * self.height, Pixel::default());
        self.passes = 0;
        self.next_tile = 0;
    }

    /// Traza hasta acabar la pasada actual o agotar el tiempo. Devuelve si la
    /// pasada ha terminado.
    pub fn advance(&mut self, budget: Duration) -> bool {
        let Some(camera) = self.camera.filter(|_| !self.pixels.is_empty()) else { return true };
        let start = Instant::now();
        let (width, height) = (self.width, self.height);
        let tangent = camera.tan_half_fov;
        let aspect = width as f32 / height as f32;
        let has_glass = self.instances.iter().any(|i| i.glass * (1.0 - i.metallic) > 0.0);
        let scene = SceneRef(kernels::Scene {
            tlas: self.tlas.nodes(),
            instances: self.instances.as_ptr(),
            lamps: self.lamps.as_ptr(),
            sky: if self.sky_colors.is_empty() { std::ptr::null() } else { self.sky_colors.as_ptr() },
            eye: camera.eye.to_array(),
            forward: camera.forward.to_array(),
            right: (camera.right * (tangent * aspect)).to_array(),
            up: (camera.up * tangent).to_array(),
            sun_direction: self.light.sun_direction,
            sun: self.light.sun,
            zenith: self.light.zenith,
            horizon: self.light.horizon,
            ground: self.light.ground,
            width: width as u32,
            height: height as u32,
            max_bounces: if has_glass { MAX_GLASS_BOUNCES } else { MAX_BOUNCES },
            has_glass: has_glass as u32,
            lamp_count: self.lamps.len() as u32,
        });
        let pixels = Shared(self.pixels.as_mut_ptr());
        let (columns, rows) = (width.div_ceil(TILE), height.div_ceil(TILE));
        let total = columns * rows;
        let round = self.pool.threads() * 4;
        let (trace, sample) = (self.kernels.trace, self.passes);
        while self.next_tile < total {
            let first = self.next_tile;
            let count = round.min(total - first);
            self.pool.run(count, &|i| {
                let tile = first + i;
                let (x, y) = (tile % columns * TILE, tile / columns * TILE);
                let (x1, y1) = ((x + TILE).min(width), (y + TILE).min(height));
                // SAFETY: la escena apunta a datos de `self`, vivos y sin
                // cambios durante la llamada; las baldosas son disjuntas.
                unsafe {
                    let scene = scene.get();
                    trace(scene, x as u32, y as u32, x1 as u32, y1 as u32, sample, pixels.get());
                }
            });
            self.next_tile += count;
            if start.elapsed() >= budget {
                break;
            }
        }
        let done = self.next_tile == total;
        if done {
            self.next_tile = 0;
            self.passes += 1;
        }
        done
    }

    /// Convierte lo acumulado en imagen, con reducción de ruido opcional.
    pub fn resolve(&mut self, denoise: bool, exposure: f32, image: &mut Image) {
        let (width, height) = (self.width, self.height);
        image.resize(width, height);
        if self.pixels.is_empty() {
            return;
        }
        const ROWS: usize = 16;
        let bands = height.div_ceil(ROWS);
        let (w, h) = (width as i32, height as i32);
        let range = |i: usize| ((i * ROWS) as i32, ((i + 1) * ROWS).min(height) as i32);
        let pixels = Source(self.pixels.as_ptr());
        let k = self.kernels;

        let plane = width * height;
        let gap = plane as i32;
        let mut filtered = Source(std::ptr::null());
        if denoise {
            for buffer in &mut self.planes {
                buffer.resize(plane * 4, 0.0);
            }
            let [a, b, guide] = &mut self.planes;
            let guide = Shared(guide.as_mut_ptr());
            let (mut from, mut to) = (Shared(a.as_mut_ptr()), Shared(b.as_mut_ptr()));
            // SAFETY: búferes de 4 planos; cada banda escribe sus filas.
            self.pool.run(bands, &|i| unsafe {
                let (y0, y1) = range(i);
                (k.prepare)(pixels.get(), from.get(), guide.get(), w, gap, y0, y1);
            });
            // Con más muestras queda menos ruido, así que se filtra menos.
            let mut tolerance = 6.0 / (self.passes.max(1) as f32).sqrt();
            for pass in 0..FILTER_PASSES {
                // SAFETY: igual que arriba; `from` y `to` son búferes distintos.
                self.pool.run(bands, &|i| unsafe {
                    let (y0, y1) = range(i);
                    (k.filter)(from.get(), guide.get(), to.get(), w, h, gap, y0, y1, 1 << pass, tolerance);
                });
                std::mem::swap(&mut from, &mut to);
                tolerance *= 0.6;
            }
            filtered = Source(from.get());
        }
        let out = Shared(image.pixels_mut().as_mut_ptr());
        // SAFETY: la imagen tiene width * height píxeles y las bandas no se solapan.
        self.pool.run(bands, &|i| unsafe {
            let (y0, y1) = range(i);
            (k.resolve)(pixels.get(), filtered.get(), out.get(), w, gap, y0, y1, exposure);
        });
    }
}

fn luminance([r, g, b]: [f32; 3]) -> f32 {
    r * 0.2126 + g * 0.7152 + b * 0.0722
}

struct SceneRef(kernels::Scene);
// SAFETY: solo se lee.
unsafe impl Sync for SceneRef {}
impl SceneRef {
    fn get(&self) -> &kernels::Scene {
        &self.0
    }
}

struct Source<T>(*const T);
// SAFETY: solo se lee.
unsafe impl<T: Sync> Sync for Source<T> {}
impl<T> Source<T> {
    fn get(&self) -> *const T {
        self.0
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::{cube, sphere, torus};
    use edilpir_math::vec3;

    fn camera(distance: f32, tan_half_fov: f32) -> Camera {
        Camera {
            eye: vec3(0.0, 0.0, distance),
            right: vec3(1.0, 0.0, 0.0),
            up: Vec3::Y,
            forward: vec3(0.0, 0.0, -1.0),
            tan_half_fov,
            near: 0.01,
        }
    }

    fn tracer(scene: &Scene, camera: Camera, size: usize, passes: u32) -> PathTracer {
        let mut tracer = PathTracer::new(Arc::new(Pool::new(4)));
        tracer.set_scene(scene);
        tracer.set_view(camera, size, size);
        while tracer.passes() < passes {
            tracer.advance(Duration::MAX);
        }
        tracer
    }

    /// Dentro de una luz uniforme de valor 1, una superficie blanca devuelve 1.
    /// Detecta errores en el muestreo, los pesos y la ruleta rusa.
    #[test]
    fn white_furnace_conserves_energy() {
        // Con rugosidad 1, GGX sin los rebotes entre microfacetas solo devolvería
        // 1 - ln 2 = 0,307 en incidencia normal, y algo más al inclinarse.
        for (metallic, roughness, low, high) in [
            (0.0, 1.0, 0.95, 1.01),
            (0.0, 0.3, 0.95, 1.01),
            (1.0, 0.1, 0.98, 1.01),
            (1.0, 0.4, 0.98, 1.01),
            (1.0, 0.7, 0.98, 1.01),
            (1.0, 1.0, 0.98, 1.01),
        ] {
            let mut scene = Scene::default();
            let ball = scene.add("Bola", Arc::new(sphere(1.0, 128, 64)), true);
            ball.material.color = [1.0; 3];
            ball.material.metallic = metallic;
            ball.material.roughness = roughness;
            let mut tracer = tracer(&scene, camera(5.0, 0.1), 32, 0);
            let one = [1.0; 3];
            tracer.light =
                Light { sun: [0.0; 3], zenith: one, horizon: one, ground: one, ..tracer.light };
            while tracer.passes() < 128 {
                tracer.advance(Duration::MAX);
            }
            let sum: f32 = tracer.pixels.iter().map(|p| p.color[1] / p.count).sum();
            let mean = sum / tracer.pixels.len() as f32;
            assert!((low..high).contains(&mean), "metal {metallic}, rugosidad {roughness}: {mean}");
        }
    }

    /// La vista ortográfica mira desde muy lejos, y eso no debe comerse las sombras
    /// donde un objeto se apoya ni los objetos pequeños.
    #[test]
    fn a_very_distant_eye_sees_the_same() {
        let mut scene = Scene::default();
        scene.add("Pared", Arc::new(cube(1.0)), false).transform.position.z = -0.5;
        for i in 0..5 {
            let o = scene.add("Bola", Arc::new(sphere(0.02, 24, 12)), true);
            o.transform.position = vec3(i as f32 * 0.09 - 0.18, 0.0, 0.02);
        }
        let image = |away: f32| {
            let t = tracer(&scene, camera(3.0 * away, 0.1 / away), 48, 96);
            t.pixels.iter().map(|p| p.color[1] / p.count).collect::<Vec<_>>()
        };
        // Desde 64 y 256 veces más lejos ya no queda perspectiva que las distinga.
        let (near, far) = (image(64.0), image(256.0));
        let apart: f32 = near.iter().zip(&far).map(|(a, b)| (a - b).abs()).sum::<f32>() / near.len() as f32;
        let level: f32 = near.iter().sum::<f32>() / near.len() as f32;
        assert!(apart < 0.05 * level, "{apart} de {level}");
        // Lo que se ve es lo mismo que de cerca, salvo la perspectiva.
        let close = image(1.0).iter().sum::<f32>() / near.len() as f32;
        assert!((close - level).abs() < 0.03 * level, "{close} y {level}");
    }

    /// Un relieve con la misma inclinación en todas partes ilumina como si se
    /// inclinara la superficie; un mapa liso no cambia nada.
    #[test]
    fn maps_change_normals_and_roughness_as_expected() {
        use edilpir_geometry::{EditMesh, Unwrap};
        let one = |color: u32| {
            Some(Arc::new(Texture::new("m", edilpir_scene::encode_png(1, 1, &[color])).unwrap()))
        };
        let flat = edilpir_geometry::plane(4.0);
        let mut mapped = EditMesh::from(&flat);
        mapped.unwrap(&[0], Unwrap::Box);
        let mapped = Arc::new(mapped.to_mesh().unwrap());
        let light = |mesh: &Arc<Mesh>, relief, rough: f32, map| {
            let mut scene = Scene::default();
            let o = scene.add("Plano", mesh.clone(), false);
            o.material.roughness = rough;
            o.transform.rotation.x = std::f32::consts::FRAC_PI_2; // de cara a la cámara
            o.material.mapped = mesh.uvs().is_some();
            (o.maps.relief, o.maps.roughness) = (relief, map);
            scene.world.sun_azimuth = std::f32::consts::FRAC_PI_4;
            scene.world.sun_elevation = 0.0;
            scene.world.sky_strength = 0.0;
            let t = tracer(&scene, camera(2.0, 0.3), 16, 64);
            t.pixels.iter().map(|p| p.color[1] / p.count).sum::<f32>() / 256.0
        };
        for mesh in [&Arc::new(flat), &mapped] {
            let base = light(mesh, None, 1.0, None);
            let ratio = |map| light(mesh, one(map), 1.0, None) / base;
            let same = ratio(0x8080FF);
            assert!((same - 1.0).abs() < 0.01, "{same} {base}");
            // 30 grados hacia el sol, que está a 45, y hacia el otro lado.
            let (toward, away) = (ratio(0xBF80EE), ratio(0x4080EE));
            assert!((toward - 1.366).abs() < 0.05 && (away - 0.366).abs() < 0.05, "{toward} {away}");
        }
        let half = light(&mapped, None, 1.0, one(0x008000));
        assert!((half / light(&mapped, None, 0.502, None) - 1.0).abs() < 0.01);
    }

    /// Un cristal sin color no absorbe: reparte la luz, pero no se pierde.
    #[test]
    fn glass_conserves_energy_and_metal_hides_it() {
        for (roughness, smooth) in [(0.0, true), (0.0, false), (0.4, true)] {
            let mut scene = Scene::default();
            let ball = scene.add("Bola", Arc::new(sphere(1.0, 128, 64)), smooth);
            ball.material.color = [1.0; 3];
            ball.material.glass = 1.0;
            ball.material.roughness = roughness;
            let mut tracer = tracer(&scene, camera(5.0, 0.1), 32, 0);
            let one = [1.0; 3];
            tracer.light =
                Light { sun: [0.0; 3], zenith: one, horizon: one, ground: one, ..tracer.light };
            while tracer.passes() < 128 {
                tracer.advance(Duration::MAX);
            }
            let sum: f32 = tracer.pixels.iter().map(|p| p.color[1] / p.count).sum();
            let mean = sum / tracer.pixels.len() as f32;
            let low = if roughness > 0.0 { 0.93 } else { 0.98 };
            assert!((low..1.01).contains(&mean), "rugosidad {roughness}, {smooth}: {mean}");
        }
    }

    /// Luz media de un suelo visto a través de `pane`, con el sol detrás.
    fn floor_light(pane: Option<(f32, [f32; 3])>) -> [f32; 3] {
        let mut scene = Scene::default();
        let wall = scene.add("Pared", Arc::new(cube(10.0)), false);
        wall.transform.position.z = -5.0;
        wall.material.roughness = 1.0;
        wall.material.color = [0.1; 3]; // para que apenas rebote luz en el cristal
        if let Some((glass, color)) = pane {
            let pane = scene.add("Cristal", Arc::new(cube(1.0)), false);
            pane.transform.scale = vec3(8.0, 8.0, 0.1);
            pane.transform.position.z = 1.0;
            (pane.material.glass, pane.material.color) = (glass, color);
        }
        // La cámara está entre el cristal y la pared.
        let mut tracer = tracer(&scene, camera(0.8, 0.05), 16, 0);
        tracer.light = Light {
            sun_direction: [0.0, 0.0, 1.0],
            sun: [2.0; 3],
            zenith: [0.0; 3],
            horizon: [0.0; 3],
            ground: [0.0; 3],
        };
        while tracer.passes() < 32 {
            tracer.advance(Duration::MAX);
        }
        let n = tracer.pixels.len() as f32;
        [0, 1, 2].map(|c| tracer.pixels.iter().map(|p| p.color[c] / p.count).sum::<f32>() / n)
    }

    #[test]
    fn sunlight_goes_through_glass_and_takes_its_color() {
        let open = floor_light(None);
        let shut = floor_light(Some((0.0, [1.0; 3])));
        assert!(open[0] > 0.05 && shut[0] < 0.05 * open[0], "{open:?} {shut:?}");
        let tinted = floor_light(Some((1.0, [1.0, 0.25, 0.0])));
        // Cada una de las dos caras refleja el 4 %.
        let expected = [0.96 * 0.96, 0.96 * 0.96 * 0.25, 0.0];
        for c in 0..3 {
            assert!((tinted[c] / open[c] - expected[c]).abs() < 0.05, "{tinted:?} {open:?}");
        }
    }

    /// Media de los colores de una zona de la cara de un cubo, vista de frente.
    fn face_color(pattern: Pattern, texture: Option<Arc<Texture>>) -> impl Fn(f32, f32) -> [u8; 3] {
        let mut scene = Scene::default();
        let block = scene.add("Cubo", Arc::new(cube(1.0)), false);
        block.transform.position = vec3(0.5, 0.5, -0.5);
        block.material.pattern = pattern;
        block.material.color = [1.0; 3];
        block.material.second = [0.0; 3];
        block.material.roughness = 1.0;
        block.texture = texture;
        // El dibujo está centrado en el objeto: dos cuadros por lado.
        block.material.pattern_scale = 1.0;
        let mut view = camera(2.0, 0.25);
        (view.eye.x, view.eye.y) = (0.5, 0.5);
        let tracer = tracer(&scene, view, 32, 8);
        move |x, y| {
            let p = &tracer.pixels[(y * 32.0) as usize * 32 + (x * 32.0) as usize];
            p.albedo.map(|a| (a / p.count * 255.0).round() as u8)
        }
    }

    #[test]
    fn patterns_and_images_have_the_right_orientation() {
        let at = face_color(Pattern::Checker, None);
        assert_eq!((at(0.25, 0.25), at(0.75, 0.75)), (at(0.75, 0.25).map(|c| 255 - c), at(0.25, 0.25)));
        // Rojo y verde arriba; azul y blanco abajo. La cara la muestra entera.
        let raw = [0, 255, 0, 0, 0, 255, 0, 0, 0, 0, 255, 255, 255, 255];
        let image = Texture::new("x", edilpir_scene::stored_png(2, 2, &raw)).unwrap();
        let at = face_color(Pattern::Image, Some(Arc::new(image)));
        // Con solo 2x2 píxeles la interpolación mezcla algo los vecinos.
        let main = |x, y| at(x, y).map(|c| c > 200);
        assert_eq!(main(0.25, 0.25), [true, false, false]);
        assert_eq!(main(0.75, 0.25), [false, true, false]);
        assert_eq!(main(0.25, 0.75), [false, false, true]);
        assert_eq!(main(0.75, 0.75), [true; 3]);
        let at = face_color(Pattern::Noise, None);
        assert_ne!(at(0.2, 0.2), at(0.8, 0.6));
    }

    /// Un plano mate bajo un sol vertical refleja color * sol / pi.
    #[test]
    fn sunlight_matches_the_analytic_value() {
        let mut scene = Scene::default();
        let wall = scene.add("Pared", Arc::new(cube(10.0)), false);
        wall.transform.position.z = -5.0;
        wall.material.color = [0.0, 0.5, 0.0];
        wall.material.roughness = 1.0;
        let mut tracer = tracer(&scene, camera(4.0, 0.05), 16, 0);
        tracer.light = Light {
            sun_direction: vec3(0.0, 0.6, 0.8).to_array(),
            sun: [2.0; 3],
            zenith: [0.0; 3],
            horizon: [0.0; 3],
            ground: [0.0; 3],
        };
        while tracer.passes() < 64 {
            tracer.advance(Duration::MAX);
        }
        let n = tracer.pixels.len() as f32;
        let mean = |c: usize| tracer.pixels.iter().map(|p| p.color[c] / p.count).sum::<f32>() / n;
        // Restar un canal negro elimina el brillo, que es igual en todos salvo F0.
        let expected = 0.5 * 0.96 * 2.0 * 0.8 / std::f32::consts::PI;
        assert!((mean(1) - mean(0) - expected).abs() < 0.01, "{} != {expected}", mean(1) - mean(0));
    }

    /// El BVH debe dar lo mismo que probar todos los triángulos.
    #[test]
    fn traversal_matches_brute_force() {
        let mut scene = Scene::default();
        for i in 0..6 {
            let mesh = if i % 2 == 0 { torus(0.6, 0.25, 24, 12) } else { cube(0.8) };
            let object = scene.add("Pieza", Arc::new(mesh), false);
            let k = i as f32;
            object.transform.position = vec3((k * 1.7).sin(), (k * 2.3).cos(), k * 0.3 - 1.0);
            object.transform.rotation = vec3(k, k * 0.5, -k);
            object.transform.scale = vec3(1.0, 0.5 + k * 0.2, if i == 3 { -1.0 } else { 1.0 });
        }
        let view = camera(5.0, 0.5);
        let size = 48;
        // Muchas muestras no hacen falta: la profundidad media se compara con la
        // de rayos por el centro del píxel solo en su presencia o ausencia.
        let tracer = tracer(&scene, view, size, 1);
        let mut disagreements = 0;
        for (i, pixel) in tracer.pixels.iter().enumerate() {
            let to = |v: usize| (v as f32 + 0.5) / size as f32 * 2.0 - 1.0;
            let d = view.forward
                + view.right * (to(i % size) * 0.5)
                + view.up * (-to(i / size) * 0.5);
            let d = d.normalized();
            let hit = scene.objects.iter().any(|o| {
                let m = o.transform.matrix();
                o.mesh.triangles().iter().any(|t| {
                    let [a, b, c] = t.map(|i| m.point(o.mesh.positions()[i as usize]));
                    let (e1, e2, s) = (b - a, c - a, view.eye - a);
                    let p = d.cross(e2);
                    let inv = 1.0 / e1.dot(p);
                    let (u, q) = (s.dot(p) * inv, s.cross(e1));
                    let v = d.dot(q) * inv;
                    u >= 0.0 && v >= 0.0 && u + v <= 1.0 && e2.dot(q) * inv > 0.0
                })
            });
            disagreements += (hit != (pixel.depth > 0.0)) as usize;
        }
        // Solo pueden diferir los píxeles de silueta, por el desplazamiento
        // aleatorio del rayo dentro del píxel.
        assert!(disagreements < tracer.pixels.len() / 25, "{disagreements} píxeles distintos");
    }

    #[test]
    fn threads_and_time_slices_do_not_change_the_result() {
        let mut scene = Scene::default();
        scene.add("Toro", Arc::new(torus(1.0, 0.4, 32, 16)), true);
        let whole = tracer(&scene, camera(4.0, 0.5), 80, 2);
        let mut sliced = PathTracer::new(Arc::new(Pool::new(1)));
        sliced.set_scene(&scene);
        sliced.set_view(camera(4.0, 0.5), 80, 80);
        while sliced.passes() < 2 {
            sliced.advance(Duration::ZERO);
        }
        assert_eq!(whole.pixels, sliced.pixels);
    }

    #[test]
    fn background_preparation_gives_the_same_image() {
        let mut scene = Scene::default();
        scene.add("Toro", Arc::new(torus(1.0, 0.4, 200, 100)), true);
        let direct = tracer(&scene, camera(4.0, 0.5), 48, 1);
        let mut t = PathTracer::new(Arc::new(Pool::new(4)));
        let (sender, woken) = mpsc::channel();
        t.set_waker(Arc::new(move || sender.send(()).unwrap()));
        assert!(!t.prepare(&scene));
        woken.recv_timeout(Duration::from_secs(30)).unwrap();
        assert!(t.prepare(&scene));
        t.set_scene(&scene);
        t.set_view(camera(4.0, 0.5), 48, 48);
        t.advance(Duration::MAX);
        assert_eq!(t.pixels, direct.pixels);
    }

    #[test]
    fn denoising_reduces_error() {
        let mut scene = Scene::default();
        scene.add("Toro", Arc::new(torus(1.0, 0.4, 64, 32)), true);
        let view = camera(4.0, 0.5);
        let resolve = |passes, denoise| {
            let mut image = Image::default();
            tracer(&scene, view, 96, passes).resolve(denoise, 1.0, &mut image);
            image
        };
        let reference = resolve(256, false);
        let error = |image: Image| -> i64 {
            let green = |p: &u32| (p >> 8 & 255) as i64;
            image.pixels().iter().zip(reference.pixels()).map(|(a, b)| (green(a) - green(b)).pow(2)).sum()
        };
        let (noisy, clean) = (error(resolve(2, false)), error(resolve(2, true)));
        assert!(clean * 2 < noisy, "{clean} frente a {noisy}");
    }

    #[test]
    fn all_cpu_levels_agree() {
        let mut scene = Scene::default();
        scene.add("Toro", Arc::new(torus(1.0, 0.4, 32, 16)), true);
        let means: Vec<f32> = kernels::supported()
            .into_iter()
            .map(|level| {
                let mut t = PathTracer::with_kernels(Arc::new(Pool::new(4)), level);
                t.set_scene(&scene);
                t.set_view(camera(4.0, 0.5), 64, 64);
                (0..16).for_each(|_| assert!(t.advance(Duration::MAX)));
                t.pixels.iter().map(|p| p.color[1] / p.count).sum::<f32>() / 4096.0
            })
            .collect();
        assert!(means.iter().all(|m| (m - means[0]).abs() < 0.005), "{means:?}");
    }

    /// Muestrear las lámparas reparte la luz de otra forma, pero la suma es la
    /// misma; y con lámparas pequeñas el ruido baja mucho.
    #[test]
    fn sampling_lamps_changes_the_noise_but_not_the_light() {
        for (size, roughness, metallic, glass) in
            [(0.3, 1.0, 0.0, 0.0), (1.5, 0.3, 0.0, 0.0), (1.5, 0.3, 1.0, 0.0), (1.5, 0.6, 0.0, 0.5), (0.25, 1.0, 0.0, 0.0)]
        {
            let mut scene = Scene::default();
            scene.world.sun_strength = 0.0;
            scene.world.sky_strength = 0.0;
            let wall = scene.add("Pared", Arc::new(cube(10.0)), false);
            wall.transform.position.z = -5.0;
            wall.material.color = [0.8; 3];
            wall.material.roughness = roughness;
            wall.material.metallic = metallic;
            wall.material.glass = glass;
            for (x, pattern) in [(1.0, Pattern::Plain), (-1.4, Pattern::Checker)] {
                // La más pequeña, con cien mil triángulos.
                let shape = if size == 0.25 { sphere(size, 320, 160) } else { cube(size) };
                let lamp = scene.add("Lámpara", Arc::new(shape), false);
                lamp.transform.position = vec3(x, 0.4, 1.2);
                lamp.transform.rotation = vec3(0.4, 0.3, 0.0);
                lamp.transform.scale = vec3(1.0, 0.5, 1.0);
                lamp.material.emission = 4.0;
                lamp.material.color = [1.0; 3];
                lamp.material.second = [0.2; 3];
                lamp.material.pattern = pattern;
                lamp.material.pattern_scale = 3.0;
            }
            let measure = |sampled: bool| {
                let mut t = tracer(&scene, camera(3.0, 0.2), 32, 0);
                assert!(!t.lamps.is_empty());
                if !sampled {
                    t.lamps.clear();
                    t.instances.iter_mut().for_each(|i| i.light_density = 0.0);
                }
                let mean = |t: &PathTracer| -> Vec<f64> {
                    t.pixels.iter().map(|p| (p.color[1] / p.count) as f64).collect()
                };
                while t.passes() < 16 {
                    t.advance(Duration::MAX);
                }
                let early = mean(&t);
                while t.passes() < 768 {
                    t.advance(Duration::MAX);
                }
                let late = mean(&t);
                let noise: f64 = early.iter().zip(&late).map(|(a, b)| (a - b).powi(2)).sum();
                (late.iter().sum::<f64>() / 1024.0, noise)
            };
            let ((with, noise), (without, noise_before)) = (measure(true), measure(false));
            println!("{size} {roughness}: {with:.4} {without:.4}, ruido {:.1}", noise_before / noise);
            assert!((with / without - 1.0).abs() < 0.02, "{size} {roughness}: {with} {without}");
            let gain = if size < 1.0 { 20.0 } else { 1.0 };
            assert!(noise * gain < noise_before, "{size} {roughness}: {noise} {noise_before}");
        }
    }

    /// La vista de trabajo y el render deben mostrar el mismo dibujo en el mismo
    /// sitio, con el objeto girado, deformado y cortado por el borde.
    #[test]
    fn the_viewport_draws_the_same_pattern() {
        let mut rows = Vec::new();
        for y in 0..8 {
            rows.push(0);
            (0..8).for_each(|x| rows.extend([if (x < 3) != (y < 5) { 255 } else { 0 }; 3]));
        }
        let image = Arc::new(Texture::new("x", edilpir_scene::stored_png(8, 8, &rows)).unwrap());
        for (pattern, mapped) in [
            (Pattern::Checker, false),
            (Pattern::Image, false),
            (Pattern::Checker, true),
            (Pattern::Image, true),
        ] {
            let mut scene = Scene::default();
            let mut mesh = edilpir_geometry::EditMesh::from(&cube(2.0));
            mesh.unwrap(&[0, 1, 2, 3, 4, 5], edilpir_geometry::Unwrap::Pieces);
            let block = scene.add("Cubo", Arc::new(mesh.to_mesh().unwrap()), false);
            block.material.mapped = mapped;
            block.transform.rotation = vec3(0.5, 0.7, 0.2);
            block.transform.scale = vec3(1.4, 1.0, 0.8);
            block.material.pattern = pattern;
            block.material.color = [1.0; 3];
            block.material.second = [0.0; 3];
            block.material.pattern_scale = if mapped { 4.0 } else { 0.9 };
            block.texture = Some(image.clone());
            let (view, size) = (camera(3.0, 0.5), 128);
            let traced = tracer(&scene, view, size, 8);
            let object = &scene.objects[0];
            let mut drawn = Image::new(size, size);
            let instance = edilpir_raster::Instance {
                mesh: &object.mesh,
                transform: object.transform.matrix(),
                color: [1.0; 3],
                look: Some(look(object)),
                selected: false,
                highlighted: &[],
            };
            let options = edilpir_raster::Options::default();
            edilpir_raster::Renderer::new(Arc::new(Pool::new(4)))
                .render(&[instance], &view, options, &mut drawn);
            let (mut light, mut dark, mut wrong) = (0, 0, 0);
            for (pixel, color) in traced.pixels.iter().zip(drawn.pixels()) {
                // Solo donde no hay un borde dentro del píxel. El fondo no es gris.
                if color >> 16 & 255 != color & 255 {
                    continue;
                }
                match (pixel.depth > 0.0, pixel.albedo[1] / pixel.count) {
                    (true, a) if a > 0.99 => {
                        wrong += (color & 255 < 80) as usize;
                        light += 1;
                    }
                    (true, a) if a < 0.01 => {
                        wrong += (color & 255 > 70) as usize;
                        dark += 1;
                    }
                    _ => {}
                }
            }
            assert!(light > 1500 && dark > 1500, "{pattern:?}: {light} {dark}");
            // De canto, la vista usa la imagen reducida y puede variar algún píxel.
            assert!(wrong * 200 < light + dark, "{pattern:?}: {wrong} de {}", light + dark);
            println!("{pattern:?} {mapped}: {wrong} de {}", light + dark);
        }
    }
}
