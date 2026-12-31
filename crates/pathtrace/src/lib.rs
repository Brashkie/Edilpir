//! Path tracer progresivo por CPU.
//!
//! El trazado, la organización del trabajo (Zig) y el filtrado (C y ensamblador) están en
//! `edilpir-kernels`. Aquí se guardan las mallas ya preparadas y se describe la escena.
//!
//! Hay dos niveles de BVH: el de cada malla se construye una vez y se conserva;
//! al mover un objeto solo se rehace el pequeño árbol de instancias.

use edilpir_geometry::Mesh;
use edilpir_kernels::compose::{OBJECT, wants};
use edilpir_kernels::render::{self, MOST_OUTLINES, Outline, Render, Shape, Steps};
use edilpir_kernels::{self as kernels, Kernels, bvh::Bvh, tasks::Pool};
use edilpir_math::Vec3;
use edilpir_raster::{Camera, Image, Look, Paint};
use edilpir_scene::{Lens, Object, ObjectId, Pattern, Scene, Sky};
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, TryRecvError};
use std::time::Duration;

/// Hasta este tamaño una malla se prepara en el acto: tarda pocos milisegundos.
const INSTANT_TRIANGLES: usize = 20_000;

/// Color y dibujo de un objeto para la vista, que se ven como en el render.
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
        nodes: object.nodes(),
    }
}

/// El sol y el cielo de una escena, para el núcleo.
pub fn world(scene: &Scene) -> render::World {
    let w = scene.world;
    render::World {
        sun_azimuth: w.sun_azimuth,
        sun_elevation: w.sun_elevation,
        sun_strength: w.sun_strength,
        sky_strength: w.sky_strength,
        sky: (w.sky == Sky::Air) as u32,
        haze: w.haze,
        rest: [0.0; 3],
        lens: w.lens,
    }
}

/// Datos de una malla. `ffi` apunta a lo demás, que nunca se modifica.
struct MeshData {
    mesh: Arc<Mesh>,
    _bvh: Bvh,
    ffi: Box<kernels::Blas>,
}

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
        MeshData { mesh, _bvh: bvh, ffi }
    }
}

/// Aviso, desde otro hilo, de que hay algo nuevo que mostrar.
pub type Waker = Arc<dyn Fn() + Send + Sync>;

pub struct PathTracer {
    pool: Arc<Pool>,
    kernels: &'static Kernels,
    render: Render,
    /// Mallas que está preparando otro hilo; el canal se cierra al terminar.
    building: Option<Receiver<MeshData>>,
    waker: Option<Waker>,
    /// Por dirección de la malla, que `MeshData` mantiene viva.
    meshes: HashMap<usize, MeshData>,
    /// La escena cargada: mantiene vivas las imágenes que señala el núcleo.
    scene: Scene,
    /// Solo para aprovechar su sitio.
    shapes: Vec<Shape>,
    /// Las siluetas que usan los nodos.
    outlines: Vec<Outline>,
}

impl PathTracer {
    pub fn new(pool: Arc<Pool>) -> PathTracer {
        PathTracer::with_kernels(pool, kernels::best())
    }

    pub fn with_kernels(pool: Arc<Pool>, kernels: &'static Kernels) -> PathTracer {
        PathTracer {
            render: Render::new(pool.clone(), &kernels.render),
            pool,
            kernels,
            building: None,
            waker: None,
            meshes: HashMap::new(),
            scene: Scene::default(),
            shapes: Vec::new(),
            outlines: Vec::new(),
        }
    }

    pub fn pool(&self) -> &Pool {
        &self.pool
    }

    pub fn level(&self) -> &'static str {
        self.kernels.name
    }

    /// Muestras por píxel terminadas.
    pub fn passes(&self) -> u32 {
        self.render.passes()
    }

    pub fn set_waker(&mut self, waker: Waker) {
        self.waker = Some(waker);
    }

    /// Las mallas de la escena, sin repetir.
    fn distinct<'a>(&self, scene: &'a Scene) -> HashMap<usize, &'a Arc<Mesh>> {
        const BLOCK: usize = 2048;
        let objects = &scene.objects[..];
        let mut parts = vec![HashMap::new(); objects.len().div_ceil(BLOCK)];
        self.pool.for_each_mut(&mut parts, |b, seen| {
            let mut last = 0;
            for object in &objects[b * BLOCK..((b + 1) * BLOCK).min(objects.len())] {
                // Las copias suelen ir seguidas.
                let at = address(&object.mesh);
                if at != last {
                    seen.insert(at, &object.mesh);
                    last = at;
                }
            }
        });
        parts.into_iter().flatten().collect()
    }

    /// Prepara las mallas de la escena sin bloquear. Devuelve true cuando
    /// `set_scene` puede cargarla en el acto; si no, avisará al terminar.
    pub fn prepare(&mut self, scene: &Scene) -> bool {
        while let Some(receiver) = &self.building {
            match receiver.try_recv() {
                Ok(data) => {
                    self.meshes.insert(address(&data.mesh), data);
                }
                Err(TryRecvError::Empty) => return false,
                Err(TryRecvError::Disconnected) => self.building = None,
            }
        }
        let wanted = self.distinct(scene);
        // Las que se prepararon y ya no hacen falta: si las mallas cambian a cada momento,
        // puede que ninguna escena llegue a cargarse. Las de la cargada las usa el núcleo.
        if self.meshes.keys().any(|at| !wanted.contains_key(at)) {
            let loaded = self.distinct(&self.scene);
            self.meshes.retain(|at, _| wanted.contains_key(at) || loaded.contains_key(at));
        }
        let missing: Vec<Arc<Mesh>> = wanted
            .into_iter()
            .filter(|(at, _)| !self.meshes.contains_key(at))
            .map(|(_, mesh)| mesh.clone())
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
        // Desde aquí el núcleo ya no señala nada de la escena anterior.
        let mut instances = self.render.take_instances();
        self.scene = scene.clone();
        let used = self.distinct(scene);
        self.meshes.retain(|at, _| used.contains_key(at));
        for (at, mesh) in used {
            self.meshes.entry(at).or_insert_with(|| MeshData::new(mesh.clone(), &self.pool));
        }

        let objects = &self.scene.objects[..];
        let mut shapes = std::mem::take(&mut self.shapes);
        let meshes = &self.meshes;
        // Casi siempre hay pocos objetos o comparten la malla del primero.
        let first = objects.first().map(|o| (address(&o.mesh), &*meshes[&address(&o.mesh)].ffi));
        self.pool.collect_into(&mut instances, objects.len(), |i| {
            let at = address(&objects[i].mesh);
            let known = first.filter(|(mesh, _)| *mesh == at).map(|(_, blas)| blas);
            instance(&objects[i], known.unwrap_or_else(|| &meshes[&at].ffi))
        });
        self.pool.collect_into(&mut shapes, objects.len(), |i| shape(&objects[i]));
        let world = world(scene);
        // SAFETY: `meshes` y `scene` mantienen vivo lo que señalan hasta la próxima escena,
        // y las mallas, sus árboles y las imágenes no cambian una vez hechos.
        unsafe { self.render.set_scene(instances, &shapes, &world) };
        self.shapes = shapes;
        self.watch();
    }

    /// Dice al núcleo de quién es cada objeto de los que hay que medir la silueta: suyos son
    /// también su pelo, sus copias y sus partículas.
    fn watch(&mut self) {
        let marks: Vec<u64> = if self.outlines.is_empty() {
            Vec::new()
        } else {
            let whose = |o: &Outline, id: ObjectId| id.owner().0 + 1 == o.which;
            let bits = |id| self.outlines.iter().zip(0..).fold(0, |all, (o, i)| all | u64::from(whose(o, id)) << i);
            self.scene.objects.iter().map(|o| bits(o.id)).collect()
        };
        self.render.watch(&self.outlines, &marks);
    }

    /// Cambia el acabado sin descartar lo acumulado; la abertura y el enfoque, no.
    pub fn set_finish(&mut self, lens: &Lens) {
        self.scene.world.lens = *lens;
        self.render.set_finish(lens);
    }

    /// Cambia la composición sin descartar lo acumulado, si no pide siluetas nuevas.
    /// `set_scene` no la toca: es de quien sabe en qué fotograma está.
    pub fn set_steps(&mut self, steps: Steps) {
        self.render.set_steps(steps);
        let mut list: Vec<_> = steps.nodes.iter().filter_map(wants).filter(|w| w.0 == OBJECT).map(|(_, mode, which)| Outline { mode, which }).collect();
        list.sort_unstable();
        list.dedup();
        list.truncate(MOST_OUTLINES);
        if list != self.outlines {
            self.outlines = list;
            self.watch();
        }
    }

    /// Cambia la vista y descarta lo acumulado.
    pub fn set_view(&mut self, camera: Camera, width: usize, height: usize) {
        let [eye, forward, right, up] =
            [camera.eye, camera.forward, camera.right, camera.up].map(Vec3::to_array);
        let camera = render::Camera { eye, forward, right, up, tan_half_fov: camera.tan_half_fov };
        self.render.set_view(&camera, width, height);
    }

    /// Traza hasta acabar la pasada actual o agotar el tiempo. Devuelve si la
    /// pasada ha terminado.
    pub fn advance(&mut self, budget: Duration) -> bool {
        self.render.advance(budget)
    }

    /// Convierte lo acumulado en imagen, con reducción de ruido opcional.
    pub fn resolve(&mut self, denoise: bool, exposure: f32, image: &mut Image) {
        let (width, height) = self.render.size();
        image.resize(width, height);
        self.render.resolve(denoise, exposure, image.pixels_mut());
    }
}

/// Distingue las mallas mientras están vivas.
fn address(mesh: &Arc<Mesh>) -> usize {
    Arc::as_ptr(mesh).addr()
}

/// Las imágenes de normales, rugosidad y metal de un objeto. Solo valen mientras no cambie.
pub fn maps(object: &Object) -> [kernels::Map; 3] {
    object.maps.all().map(|texture| {
        texture.as_ref().map_or(kernels::Map::NONE, |texture| {
            let (width, height, pixels) = &texture.levels[0];
            kernels::Map { texels: pixels.as_ptr(), width: *width as u32, height: *height as u32 }
        })
    })
}

/// Lo que ve el trazador de un objeto. El sitio y la luz los completa el núcleo.
fn instance(object: &Object, blas: &kernels::Blas) -> kernels::Instance {
    let m = &object.material;
    let average = object.average();
    let [relief, rough_map, metal_map] = maps(object);
    kernels::Instance {
        blas,
        look: object.look(),
        relief,
        rough_map,
        metal_map,
        relief_strength: m.relief,
        to_local: [[0.0; 3]; 4],
        // Lo que sale de los nodos solo dice aquí si puede haber cristal.
        metallic: average.metallic,
        roughness: average.roughness,
        emission: m.emission.max(0.0),
        glass: average.glass,
        ior: m.ior.clamp(1.0, 4.0),
        light_density: 0.0,
        smooth: object.smooth as u32,
    }
}

fn shape(object: &Object) -> Shape {
    let (t, mesh) = (&object.transform, &object.mesh);
    let bounds = mesh.bounds().filter(|_| !object.hidden);
    let (lo, hi) = bounds.unwrap_or_default();
    Shape {
        position: t.position.to_array(),
        rotation: t.rotation.to_array(),
        scale: t.scale.to_array(),
        lo: lo.to_array(),
        hi: hi.to_array(),
        brightness: object.material.emission.max(0.0) * luminance(object.average_color()) * object.average().glow,
        positions: Vec3::arrays(mesh.positions()).as_ptr(),
        triangles: mesh.triangles().as_ptr(),
        count: if bounds.is_some() { mesh.triangles().len() } else { 0 },
    }
}

fn luminance([r, g, b]: [f32; 3]) -> f32 {
    r * 0.2126 + g * 0.7152 + b * 0.0722
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_scene::Texture;
    use edilpir_kernels::render::Light;
    use edilpir_kernels::shader::Node;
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
            *tracer.render.light_mut() = Light { sun: [0.0; 3], zenith: one, horizon: one, ground: one, ..*tracer.render.light_mut() };
            while tracer.passes() < 128 {
                tracer.advance(Duration::MAX);
            }
            let sum: f32 = tracer.render.pixels().iter().map(|p| p.color[1] / p.count).sum();
            let mean = sum / tracer.render.pixels().len() as f32;
            assert!((low..high).contains(&mean), "metal {metallic}, rugosidad {roughness}: {mean}");
        }
    }

    /// Lo que está a la distancia enfocada sale igual con la lente que sin ella, y lo demás
    /// se extiende; sin distancia se enfoca lo del centro.
    #[test]
    fn the_lens_blurs_only_what_is_out_of_focus() {
        let mut scene = Scene::default();
        scene.world.sky_strength = 0.0;
        scene.world.sun_strength = 0.0;
        let ball = scene.add("Bola", Arc::new(sphere(0.2, 32, 16)), true);
        ball.material.emission = 5.0;
        let mut lit = |aperture, focus| {
            (scene.world.lens.aperture, scene.world.lens.focus) = (aperture, focus);
            let t = tracer(&scene, camera(3.0, 0.3), 48, 48);
            t.render.pixels().iter().filter(|p| p.color[1] > 0.1).count() as f32
        };
        let sharp = lit(0.0, 0.0);
        // La superficie de delante, que es lo que hay en el centro, está a 2,8.
        for focus in [2.9, 0.0] {
            let same = lit(0.15, focus);
            assert!((same / sharp - 1.0).abs() < 0.15, "{sharp} {same}");
        }
        let (near, far) = (lit(0.15, 1.5), lit(0.15, 9.0));
        assert!(near > sharp * 1.8 && far > sharp * 1.3, "{sharp} {near} {far}");
    }

    /// La silueta de un objeto se extiende con el desenfoque, se ve a través de un cristal y no
    /// a través de lo demás, salvo que se pida entera.
    #[test]
    fn outlines_follow_the_lens_and_the_glass() {
        let mut scene = Scene::default();
        let ball = scene.add("Bola", Arc::new(sphere(0.4, 32, 16)), true).id;
        let pane = scene.add("Placa", Arc::new(cube(1.0)), false);
        pane.transform.position.z = 1.0;
        pane.transform.scale = vec3(3.0, 3.0, 0.05);
        pane.hidden = true;
        let pane = pane.id;
        // El objeto, y el resultado, que sale de él.
        let node = |op, mode, from, value: f32| {
            let (mut values, mut links) = ([0.0; 12], [u32::MAX; 6]);
            (values[0], links[0]) = (value, from);
            Node { op, mode, links, values, at: [0.0; 2] }
        };
        const SIZE: usize = 48;
        // Cuánto ocupa la silueta y en cuántos píxeles se ve a medias.
        let measure = |scene: &Scene, mode| {
            let mut t = PathTracer::new(Arc::new(Pool::new(4)));
            t.set_steps(Steps { nodes: &[node(OBJECT, mode, u32::MAX, ball.0 as f32 + 1.0), node(0, 0, 0, 1.0)], frame: 0, guests: &[] });
            t.set_scene(scene);
            t.set_view(camera(3.0, 0.3), SIZE, SIZE);
            while t.passes() < 32 {
                t.advance(Duration::MAX);
            }
            let mut image = Image::new(1, 1);
            t.resolve(true, 1.0, &mut image);
            let codes: Vec<u32> = image.pixels().iter().map(|p| p & 255).collect();
            assert_eq!(t.passes(), 32);
            // El revelado no llega al blanco del todo.
            let white = codes.iter().max().unwrap().max(&200) - 2;
            (codes.iter().filter(|c| **c >= white).count(), codes.iter().filter(|c| (8..white).contains(*c)).count())
        };
        let (full, edge) = measure(&scene, 0);
        assert!(full > 250 && edge < full / 2, "{full} {edge}");
        // Enfocado delante de la bola, el borde se abre.
        scene.world.lens = Lens { aperture: 0.15, focus: 1.2, ..Lens::default() };
        let (inner, wide) = measure(&scene, 0);
        assert!(inner < full && wide > edge * 2, "{inner} {wide}");
        scene.world.lens = Lens::default();

        // Tapada no se ve, y entera sí.
        scene.get_mut(pane).unwrap().hidden = false;
        assert_eq!(measure(&scene, 0), (0, 0));
        assert_eq!(measure(&scene, 1).0, full);
        // Tras un cristal se ve casi toda, menos lo que él refleja.
        let glass = &mut scene.get_mut(pane).unwrap().material;
        (glass.glass, glass.roughness, glass.color) = (1.0, 0.0, [1.0; 3]);
        let (clear, dim) = measure(&scene, 0);
        assert!(clear + dim > full * 4 / 5, "{clear} {dim} de {full}");
    }

    /// El acabado pasa por otro camino, que sin cambios da la misma imagen, y no descarta
    /// lo acumulado.
    #[test]
    fn finishing_keeps_the_render() {
        let mut scene = Scene::default();
        scene.add("Bola", Arc::new(sphere(1.0, 32, 16)), true).material.color = [0.8, 0.3, 0.1];
        for kernels in kernels::supported() {
            let mut t = PathTracer::with_kernels(Arc::new(Pool::new(4)), kernels);
            t.set_scene(&scene);
            t.set_view(camera(4.0, 0.4), 61, 37);
            while t.passes() < 8 {
                t.advance(Duration::MAX);
            }
            for denoise in [false, true] {
                let mut image = |lens| {
                    t.set_finish(&lens);
                    let mut image = Image::new(1, 1);
                    t.resolve(denoise, 1.0, &mut image);
                    image.pixels().to_vec()
                };
                let plain = image(Lens::default());
                let near = image(Lens { saturation: 1e-6, ..Lens::default() });
                for (a, b) in plain.iter().zip(&near) {
                    for shift in [0, 8, 16] {
                        assert!((a >> shift & 255).abs_diff(b >> shift & 255) <= 1, "{a:x} {b:x}");
                    }
                }
                let gray = image(Lens { saturation: -1.0, ..Lens::default() });
                assert!(gray.iter().all(|p| (p & 255).abs_diff(p >> 16 & 255) <= 1));
                let sum = |list: &[u32]| list.iter().map(|p| (p >> 8 & 255) as u64).sum::<u64>();
                assert!(sum(&image(Lens { exposure: 1.0, ..Lens::default() })) > sum(&plain));
                assert_eq!(image(Lens::default()), plain);
            }
            assert_eq!(t.passes(), 8);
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
            t.render.pixels().iter().map(|p| p.color[1] / p.count).collect::<Vec<_>>()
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
            t.render.pixels().iter().map(|p| p.color[1] / p.count).sum::<f32>() / 256.0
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

    /// Lo que sale de los nodos ilumina igual que lo mismo puesto en el panel.
    #[test]
    fn nodes_match_the_same_material_set_by_hand() {
        use edilpir_scene::{Material, Node};
        const NONE: u32 = u32::MAX;
        let node = |op, values: &[f32]| {
            let mut all = [0.0; 12];
            all[..values.len()].copy_from_slice(values);
            Node { op, mode: 0, links: [NONE; 6], values: all, at: [0.0; 2] }
        };
        let base = Material { color: [0.3, 0.6, 0.2], roughness: 0.4, emission: 0.8, ..Material::default() };
        let image = |nodes: &[Node], material: Material, turn: f32| {
            let mut scene = Scene::default();
            let o = scene.add("Bola", Arc::new(sphere(1.0, 64, 32)), true);
            (o.material, o.transform.rotation.z) = (material, turn);
            o.set_nodes(nodes).unwrap();
            let t = tracer(&scene, camera(4.0, 0.3), 24, 16);
            t.render.pixels().iter().map(|p| p.color).collect::<Vec<_>>()
        };
        let plain = image(&[], base, 0.0);
        // Una salida conectada a un color fijo.
        let linked = |output: usize, value: [f32; 3]| {
            let mut end = node(0, &[0.0]);
            end.links[output] = 0;
            image(&[node(2, &value), end], base, 0.0)
        };
        assert!(linked(0, base.color) == plain);
        for (output, wanted) in [
            (0, Material { color: [0.9, 0.1, 0.1], ..base }),
            (1, Material { roughness: 0.75, ..base }),
            (2, Material { metallic: 1.0, ..base }),
            (3, Material { emission: 0.4, ..base }),
            (4, Material { glass: 1.0, ..base }),
        ] {
            let value = [wanted.color, [0.75; 3], [1.0; 3], [0.5; 3], [1.0; 3]][output];
            let (nodes, hand) = (linked(output, value), image(&[], wanted, 0.0));
            let apart = nodes.iter().zip(&hand).flat_map(|(a, b)| a.iter().zip(b).map(|(a, b)| (a - b).abs()));
            assert!(apart.fold(0.0, f32::max) < 0.02 && hand != plain, "salida {output}");
        }
        // Un relieve que sube por igual inclina la superficie entera.
        let light = |slope: f32, mapped: bool| {
            let mut scene = Scene::default();
            let mut mesh = edilpir_geometry::EditMesh::from(&edilpir_geometry::plane(4.0));
            mesh.unwrap(&[0], edilpir_geometry::Unwrap::Box);
            let mesh = mesh.to_mesh().unwrap();
            // Cuánto cambia U por unidad de X.
            let (uv, at) = (mesh.uvs().unwrap()[0], mesh.triangles()[0].map(|i| mesh.positions()[i as usize].x));
            let k = (0..3).find(|&k| at[k] != at[(k + 1) % 3]).unwrap();
            let rate = (uv[(k + 1) % 3][0] - uv[k][0]) / (at[(k + 1) % 3] - at[k]);
            let o = scene.add("Plano", Arc::new(mesh), false);
            o.material.roughness = 1.0;
            o.material.mapped = mapped;
            o.transform.rotation.x = std::f32::consts::FRAC_PI_2;
            // Solo cuenta X, y 0,2126 es lo que pesa el rojo.
            let wide = if mapped { rate } else { 1.0 };
            let mut end = node(0, &[slope]);
            end.links[5] = 0;
            let place = node(3, &[0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0 / 0.2126 / wide, 0.0, 0.0]);
            o.set_nodes(&[place, end]).unwrap();
            (scene.world.sun_azimuth, scene.world.sun_elevation) = (std::f32::consts::FRAC_PI_4, 0.0);
            scene.world.sky_strength = 0.0;
            let t = tracer(&scene, camera(2.0, 0.3), 16, 64);
            t.render.pixels().iter().map(|p| p.color[1] / p.count).sum::<f32>()
        };
        for mapped in [false, true] {
            let flat = light(0.0, mapped);
            let [toward, away] = [-0.577, 0.577].map(|slope| light(slope, mapped) / flat);
            assert!((toward - 1.366).abs() < 0.05 && (away - 0.366).abs() < 0.05, "{toward} {away}");
        }
    }

    /// Un cristal sin color no absorbe: reparte la luz, pero no se pierde.
    #[test]
    fn glass_conserves_energy_and_metal_hides_it() {
        for (roughness, smooth) in [(0.0, true), (0.0, false), (0.2, true), (0.4, true), (0.8, true)] {
            let mut scene = Scene::default();
            let ball = scene.add("Bola", Arc::new(sphere(1.0, 128, 64)), smooth);
            ball.material.color = [1.0; 3];
            ball.material.glass = 1.0;
            ball.material.roughness = roughness;
            let mut tracer = tracer(&scene, camera(5.0, 0.1), 32, 0);
            let one = [1.0; 3];
            *tracer.render.light_mut() = Light { sun: [0.0; 3], zenith: one, horizon: one, ground: one, ..*tracer.render.light_mut() };
            while tracer.passes() < 128 {
                tracer.advance(Duration::MAX);
            }
            let sum: f32 = tracer.render.pixels().iter().map(|p| p.color[1] / p.count).sum();
            let mean = sum / tracer.render.pixels().len() as f32;
            assert!((0.98..1.01).contains(&mean), "rugosidad {roughness}, {smooth}: {mean}");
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
        *tracer.render.light_mut() = Light {
            sun_direction: [0.0, 0.0, 1.0],
            sun: [2.0; 3],
            zenith: [0.0; 3],
            horizon: [0.0; 3],
            ground: [0.0; 3],
        };
        while tracer.passes() < 32 {
            tracer.advance(Duration::MAX);
        }
        let n = tracer.render.pixels().len() as f32;
        [0, 1, 2].map(|c| tracer.render.pixels().iter().map(|p| p.color[c] / p.count).sum::<f32>() / n)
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
            let p = &tracer.render.pixels()[(y * 32.0) as usize * 32 + (x * 32.0) as usize];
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
        *tracer.render.light_mut() = Light {
            sun_direction: vec3(0.0, 0.6, 0.8).to_array(),
            sun: [2.0; 3],
            zenith: [0.0; 3],
            horizon: [0.0; 3],
            ground: [0.0; 3],
        };
        while tracer.passes() < 64 {
            tracer.advance(Duration::MAX);
        }
        let n = tracer.render.pixels().len() as f32;
        let mean = |c: usize| tracer.render.pixels().iter().map(|p| p.color[c] / p.count).sum::<f32>() / n;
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
        for (i, pixel) in tracer.render.pixels().iter().enumerate() {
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
        assert!(disagreements < tracer.render.pixels().len() / 25, "{disagreements} píxeles distintos");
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
        assert_eq!(whole.render.pixels(), sliced.render.pixels());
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
        assert_eq!(t.render.pixels(), direct.render.pixels());
    }

    #[test]
    fn meshes_that_change_all_the_time_do_not_pile_up() {
        let mut t = PathTracer::new(Arc::new(Pool::new(4)));
        let (sender, woken) = mpsc::channel();
        t.set_waker(Arc::new(move || sender.send(()).unwrap()));
        // Cuando una está lista, la que se quiere ver ya es otra.
        for _ in 0..6 {
            let mut scene = Scene::default();
            scene.add("Agua", Arc::new(torus(1.0, 0.4, 200, 100)), true);
            assert!(!t.prepare(&scene));
            woken.recv_timeout(Duration::from_secs(30)).unwrap();
        }
        assert!(t.meshes.len() <= 1, "{}", t.meshes.len());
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
                t.render.pixels().iter().map(|p| p.color[1] / p.count).sum::<f32>() / 4096.0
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
                assert!(t.render.lamp_count() > 0);
                if !sampled {
                    t.render.forget_lamps();
                }
                let mean = |t: &PathTracer| -> Vec<f64> {
                    t.render.pixels().iter().map(|p| (p.color[1] / p.count) as f64).collect()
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
                smooth: false,
                stuff: Default::default(),
            };
            let options = edilpir_raster::Options::default();
            edilpir_raster::Renderer::new(Arc::new(Pool::new(4)))
                .render(&[instance], &view, options, &mut drawn);
            let (mut light, mut dark, mut wrong) = (0, 0, 0);
            for (pixel, color) in traced.render.pixels().iter().zip(drawn.pixels()) {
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
