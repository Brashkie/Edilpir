//! Imagen de la vista de trabajo.
//!
//! Aquí solo están los tipos que usa el resto y el reparto entre hilos: dibuja el
//! núcleo, en `kernels/native/raster.zig`.

mod look;

pub use edilpir_kernels::raster::Style;
pub use look::{Look, Paint, Picture};

use edilpir_geometry::Mesh;
use edilpir_math::{Affine, Vec3};
use edilpir_kernels::tasks::Pool;
use edilpir_kernels::raster::{self as native, Glow, Lit, Phase, Raster, Wires};
use edilpir_kernels::render::World;
use std::sync::Arc;
use std::time::{Duration, Instant};

pub const MAX_SIZE: usize = 16384;

/// `right`, `up` y `forward` deben ser ortonormales.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Camera {
    pub eye: Vec3,
    pub right: Vec3,
    pub up: Vec3,
    pub forward: Vec3,
    /// Tangente de la mitad del campo de visión vertical.
    pub tan_half_fov: f32,
    pub near: f32,
}

#[derive(Clone, Copy, Debug)]
pub struct Instance<'a> {
    pub mesh: &'a Mesh,
    pub transform: Affine,
    /// Color lineal.
    pub color: [f32; 3],
    /// Dibujo de la superficie; sin él se usa `color`.
    pub look: Option<Look<'a>>,
    /// Se dibuja con contorno.
    pub selected: bool,
    /// Triángulos que se resaltan; puede estar vacío.
    pub highlighted: &'a [bool],
    /// Lo que solo se nota en la vista iluminada: si se ven suaves sus caras, y de qué es.
    pub smooth: bool,
    pub stuff: Stuff,
}

/// De qué está hecho un objeto, además de su color.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Stuff {
    pub metallic: f32,
    pub roughness: f32,
    pub emission: f32,
    pub glass: f32,
    pub ior: f32,
    /// Imágenes de normales, rugosidad y metal.
    pub maps: [edilpir_kernels::Map; 3],
    pub relief: f32,
}

impl Default for Stuff {
    fn default() -> Stuff {
        Stuff { metallic: 0.0, roughness: 0.5, emission: 0.0, glass: 0.0, ior: 1.45, maps: [edilpir_kernels::Map::NONE; 3], relief: 1.0 }
    }
}

/// Cómo se ilumina la vista.
#[derive(Clone, Copy, Debug, Default)]
pub struct Shine {
    pub style: Style,
    /// El sol y el cielo; hacen falta con `Style::Material`.
    pub world: Option<World>,
    /// Cuántas veces se ha dibujado ya la misma vista: la media de varias queda más suave.
    pub pass: u32,
    /// Si lo que tiene cerca lo oscurece.
    pub creases: bool,
}

/// Con más triángulos, cada uno es tan pequeño que no se nota si se suavizan.
const MOST_SMOOTH: usize = 400_000;

#[derive(Clone, Copy, Debug, Default)]
pub struct Options {
    /// Descarta las caras traseras. Sin esto se ven ambas caras.
    pub cull_backfaces: bool,
    /// Cuadrícula en el plano Y = 0.
    pub grid: bool,
    /// En lugar de la imagen, escribe en cada píxel el índice de su instancia
    /// más 1, o 0 en el fondo.
    pub ids: bool,
}

/// Línea o punto sobre la imagen, oculto por lo que tenga delante.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Mark {
    pub from: Vec3,
    pub to: Vec3,
    pub color: u32,
    /// Grosor en píxeles.
    pub width: u8,
}

impl Mark {
    pub fn point(at: Vec3, color: u32, width: u8) -> Mark {
        Mark { from: at, to: at, color, width }
    }

    /// Deja que el núcleo rellene la lista, aprovechando el sitio que ya tuviera.
    pub fn fill(marks: &mut Vec<Mark>, fill: impl FnOnce(&mut Vec<native::Mark>)) {
        let mut own = std::mem::ManuallyDrop::new(std::mem::take(marks));
        // SAFETY: es el mismo tipo en memoria, como en `native`, y cada lista tiene un
        // solo dueño. Si `fill` falla, la memoria la suelta `list`.
        let mut list = unsafe { Vec::from_raw_parts(own.as_mut_ptr().cast(), own.len(), own.capacity()) };
        fill(&mut list);
        let mut own = std::mem::ManuallyDrop::new(list);
        // SAFETY: como antes.
        *marks = unsafe { Vec::from_raw_parts(own.as_mut_ptr().cast(), own.len(), own.capacity()) };
    }

    fn native(marks: &[Mark]) -> &[native::Mark] {
        const { assert!(size_of::<Mark>() == size_of::<native::Mark>() && align_of::<Mark>() == align_of::<native::Mark>()) };
        // SAFETY: los mismos campos en el mismo orden, y `Vec3` es `repr(C)`.
        unsafe { std::slice::from_raw_parts(marks.as_ptr().cast(), marks.len()) }
    }
}

/// Imagen de píxeles `0x00RRGGBB`, fila superior primero.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Image {
    width: usize,
    height: usize,
    pixels: Vec<u32>,
}

impl Image {
    /// Las dimensiones se limitan a `MAX_SIZE`.
    pub fn new(width: usize, height: usize) -> Image {
        let mut image = Image::default();
        image.resize(width, height);
        image
    }

    pub fn resize(&mut self, width: usize, height: usize) {
        self.width = width.min(MAX_SIZE);
        self.height = height.min(MAX_SIZE);
        self.pixels.resize(self.width * self.height, 0);
    }

    pub fn width(&self) -> usize {
        self.width
    }

    pub fn height(&self) -> usize {
        self.height
    }

    pub fn pixels_mut(&mut self) -> &mut [u32] {
        &mut self.pixels
    }

    pub fn pixels(&self) -> &[u32] {
        &self.pixels
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Stats {
    /// Triángulos que sobreviven al descarte.
    pub drawn: usize,
    pub vertices: Duration,
    pub triangles: Duration,
    pub tiles: Duration,
}

impl Stats {
    pub fn total(&self) -> Duration {
        self.vertices + self.triangles + self.tiles
    }
}

/// Conserva sus búferes entre fotogramas para no reasignar memoria.
pub struct Renderer {
    pool: Arc<Pool>,
    raster: Raster,
    /// Líneas y puntos que se dibujan encima. No afectan a `Options::ids`.
    pub overlay: Vec<Mark>,
    seen: Vec<bool>,
    /// Si se pide, lo cerca que está cada píxel de la última imagen: `near / z`, o 0 donde no
    /// hay nada.
    pub far: Option<Vec<f32>>,
    /// La luz de la vista de materiales, si se ha usado.
    glow: Option<Glow>,
}

impl Renderer {
    pub fn new(pool: Arc<Pool>) -> Renderer {
        Renderer { pool, raster: Raster::default(), overlay: Vec::new(), seen: Vec::new(), far: None, glow: None }
    }

    pub fn threads(&self) -> usize {
        self.pool.threads()
    }

    /// Por cada marca de `overlay`, si se veía en el último `render`.
    pub fn overlay_seen(&self) -> &[bool] {
        &self.seen
    }

    pub fn render(&mut self, instances: &[Instance], camera: &Camera, options: Options, image: &mut Image) -> Stats {
        self.render_edited(instances, None, camera, options, None, image)
    }

    /// Como `render`, con las aristas de la malla que se edita, que no afectan a
    /// `Options::ids`, y con la luz que diga `shine`.
    pub fn render_edited(
        &mut self,
        instances: &[Instance],
        wires: Option<&Wires>,
        camera: &Camera,
        options: Options,
        shine: Option<&Shine>,
        image: &mut Image,
    ) -> Stats {
        let (width, height) = (image.width, image.height);
        if width == 0 || height == 0 {
            self.far = self.far.is_some().then(Vec::new);
            return Stats::default();
        }
        let start = Instant::now();
        let levels: Vec<Vec<native::Level>> =
            if instances.iter().any(|i| i.look.is_some()) {
                self.pool.collect(instances.len(), |i| look::levels(instances[i].look))
            } else {
                Vec::new()
            };
        let shapes = self.pool.collect(instances.len(), |i| {
            shape(&instances[i], levels.get(i).map_or(&[], |l| l), shine.is_some())
        });
        if let Some(Shine { style: Style::Material, world: Some(world), .. }) = shine {
            let glow = self.glow.get_or_insert_with(|| Glow::new(self.pool.clone()));
            // SAFETY: como en la llamada de más abajo.
            unsafe { glow.update(world, &shapes, camera.eye.to_array()) };
        } else {
            // Con otra luz no hace falta, y ocupa memoria.
            self.glow = None;
        }
        let lit = shine.map(|s| Lit::new(s.style, self.glow.as_ref(), s.pass, s.creases));
        let view = native::View {
            eye: camera.eye.to_array(),
            right: camera.right.to_array(),
            up: camera.up.to_array(),
            forward: camera.forward.to_array(),
            tan_half_fov: camera.tan_half_fov,
            near: camera.near,
            width: width as u32,
            height: height as u32,
            cull: options.cull_backfaces,
            grid: options.grid,
            ids: options.ids,
        };
        let mut far = self.far.take();
        if let Some(far) = &mut far {
            far.resize(width * height, 0.0);
        }
        let marks = if options.ids { &[][..] } else { &self.overlay };
        self.seen.clear();
        self.seen.resize(marks.len(), false);
        let (mut stats, mut last) = (Stats::default(), start);
        let done = |phase| {
            let now = Instant::now();
            let time = match phase {
                Phase::Vertices => &mut stats.vertices,
                Phase::Triangles => &mut stats.triangles,
                Phase::Tiles => &mut stats.tiles,
            };
            *time = now - last;
            last = now;
        };
        let pool = &self.pool;
        // SAFETY: las formas apuntan a mallas e imágenes prestadas durante la
        // llamada, y `Mesh` garantiza que sus índices son válidos.
        let drawn = unsafe {
            self.raster.render(
                &view,
                &shapes,
                Mark::native(marks),
                &mut self.seen,
                wires,
                &mut image.pixels,
                far.as_deref_mut(),
                lit.as_ref(),
                pool.threads(),
                |count, task| pool.run(count, task),
                done,
            )
        };
        self.far = far;
        Stats { drawn, ..stats }
    }
}

fn shape(i: &Instance, levels: &[native::Level], lit: bool) -> native::Shape {
    let (positions, triangles) = (Vec3::arrays(i.mesh.positions()), i.mesh.triangles());
    let smooth = lit && i.smooth && triangles.len() <= MOST_SMOOTH;
    let (low, high) = i.mesh.bounds().unwrap_or_default();
    let look = i.look.unwrap_or(Look {
        paint: Paint::Plain,
        color: i.color,
        second: i.color,
        scale: 1.0,
        mapped: false,
        average: i.color,
        nodes: &[],
    });
    native::Shape {
        positions: positions.as_ptr(),
        position_count: positions.len(),
        triangles: triangles.as_ptr(),
        triangle_count: triangles.len(),
        uvs: i.mesh.uvs().map_or(std::ptr::null(), |uvs| uvs.as_ptr()),
        highlighted: i.highlighted.as_ptr(),
        highlighted_count: i.highlighted.len(),
        levels: levels.as_ptr(),
        level_count: levels.len(),
        transform: [i.transform.x, i.transform.y, i.transform.z, i.transform.t].map(Vec3::to_array),
        low: low.to_array(),
        high: high.to_array(),
        color: i.color,
        look: look.kernel(),
        average: look.average,
        painted: i.look.is_some(),
        selected: i.selected,
        normals: if smooth { Vec3::arrays(i.mesh.vertex_normals()).as_ptr() } else { std::ptr::null() },
        metallic: i.stuff.metallic,
        roughness: i.stuff.roughness,
        emission: i.stuff.emission,
        glass: i.stuff.glass,
        ior: i.stuff.ior,
        maps: i.stuff.maps,
        relief_strength: i.stuff.relief,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const OUTLINE: u32 = 0x00FF_A028;
    use edilpir_geometry::{cube, torus};
    use edilpir_kernels::select::{Chosen, Mode, Model};
    use edilpir_math::vec3;

    fn camera(eye: Vec3) -> Camera {
        Camera {
            eye,
            right: vec3(1.0, 0.0, 0.0),
            up: Vec3::Y,
            forward: vec3(0.0, 0.0, -1.0),
            tan_half_fov: 0.5,
            near: 0.01,
        }
    }

    fn instance(mesh: &Mesh) -> Instance<'_> {
        Instance { mesh, transform: Affine::IDENTITY, color: [0.8, 0.3, 0.1], look: None, selected: false, highlighted: &[], smooth: false, stuff: Stuff::default() }
    }

    fn render(mesh: &Mesh, camera: &Camera, threads: usize, cull: bool) -> (Image, Stats) {
        let mut image = Image::new(333, 200);
        let stats = Renderer::new(Arc::new(Pool::new(threads))).render(
            &[instance(mesh)],
            camera,
            Options { cull_backfaces: cull, ..Default::default() },
            &mut image,
        );
        (image, stats)
    }

    #[test]
    fn result_does_not_depend_on_threads() {
        let mesh = torus(1.0, 0.4, 100, 60);
        let camera = camera(vec3(0.0, 0.2, 3.0));
        assert_eq!(render(&mesh, &camera, 1, false).0, render(&mesh, &camera, 7, false).0);
    }

    #[test]
    fn culling_a_closed_mesh_does_not_change_the_image() {
        let mesh = cube(1.0);
        let camera = camera(vec3(0.3, 0.2, 3.0));
        let (all, all_stats) = render(&mesh, &camera, 2, false);
        let (culled, culled_stats) = render(&mesh, &camera, 2, true);
        assert_eq!(all, culled);
        assert!(culled_stats.drawn > 0 && culled_stats.drawn < all_stats.drawn);
    }

    /// Desde dentro del cubo hay que recortar triángulos y no debe verse fondo.
    #[test]
    fn camera_inside_mesh_sees_no_background() {
        let camera = camera(vec3(0.1, 0.1, 0.4));
        let (empty, _) = render(&Mesh::default(), &camera, 2, false);
        let (image, _) = render(&cube(1.0), &camera, 2, false);
        assert!(image.pixels.iter().zip(&empty.pixels).all(|(a, b)| a != b));
    }

    /// Con escala negativa las caras se invierten y el descarte debe tenerlo en cuenta.
    #[test]
    fn ids_and_mirrored_instances() {
        let mesh = cube(1.0);
        let place = |x: f32, mirror: f32| {
            let mut i = instance(&mesh);
            i.transform.t.x = x;
            i.transform.x.x = mirror;
            i
        };
        let instances = [place(-1.0, 1.0), place(1.0, -1.0)];
        let options = Options { cull_backfaces: true, ids: true, grid: true };
        let mut image = Image::new(200, 100);
        let view = camera(vec3(0.0, 0.0, 4.0));
        Renderer::new(Arc::new(Pool::new(3))).render(&instances, &view, options, &mut image);
        let at = |x: usize| image.pixels[50 * 200 + x];
        assert_eq!((at(75), at(100), at(125)), (1, 0, 2));
    }

    #[test]
    fn overlapping_selected_objects_have_their_own_outline() {
        let mesh = cube(1.0);
        let outline = |selected: [bool; 2]| {
            let (mut back, mut front) = (instance(&mesh), instance(&mesh));
            (back.selected, front.selected) = (selected[0], selected[1]);
            back.transform.t.z = -1.0;
            back.transform.x.x = 3.0;
            back.transform.y.y = 3.0;
            let mut image = Image::new(200, 200);
            let view = camera(vec3(0.0, 0.0, 4.0));
            Renderer::new(Arc::new(Pool::new(2))).render(
                &[back, front],
                &view,
                Options::default(),
                &mut image,
            );
            image.pixels.iter().filter(|&&p| p == OUTLINE).count()
        };
        let [both, front] = [[true, true], [false, true]].map(outline);
        assert!(front > 100 && both > front + 100, "{both} {front}");
    }

    #[test]
    fn marks_are_hidden_by_what_is_in_front() {
        const RED: u32 = 0xFF0000;
        let mesh = cube(1.0);
        let count = |z: f32| {
            let mut image = Image::new(200, 100);
            let mut renderer = Renderer::new(Arc::new(Pool::new(2)));
            // De lado a lado, y mucho más allá de la vista.
            renderer.overlay = vec![Mark::point(vec3(0.0, 0.0, 9.0), RED, 3), Mark {
                from: vec3(-1e6, 0.0, z),
                to: vec3(1e6, 0.0, z),
                color: RED,
                width: 1,
            }];
            let view = camera(vec3(0.0, 0.0, 4.0));
            renderer.render(&[instance(&mesh)], &view, Options::default(), &mut image);
            let count = image.pixels.iter().filter(|&&p| p == RED).count();
            assert_eq!(renderer.overlay_seen(), [false, count > 0]);
            count
        };
        assert_eq!(count(0.5), 200, "sobre la cara delantera se ve entera");
        assert!((130..190).contains(&count(-0.5)), "{}", count(-0.5));
    }

    /// Desde fuera y desde tan cerca que muchas aristas se salen de la vista.
    #[test]
    fn wires_look_like_their_marks() {
        // Con pocas aristas: apretadas se funden, y no serían las mismas marcas.
        let mesh = torus(1.0, 0.4, 8, 5);
        let ends: Vec<u32> = (1..=mesh.triangles().len() as u32).map(|i| i * 3).collect();
        let sides = mesh.triangles().iter().flat_map(|t| [[t[0], t[1]], [t[1], t[2]], [t[2], t[0]]]);
        let mut edges: Vec<[u32; 2]> = sides.map(|[a, b]| [a.min(b), a.max(b)]).collect();
        edges.sort_unstable();
        edges.dedup();
        let model = Model {
            positions: Vec3::arrays(mesh.positions()),
            corners: mesh.triangles().as_flattened(),
            ends: &ends,
            edges: &edges,
            triangles: mesh.triangles(),
            to_world: Affine::IDENTITY.columns(),
        };
        let items: Vec<u32> = (0..20).collect();
        let highlight = model.highlight(&Chosen { mode: Mode::Vertex, items: &items });
        let (dark, bright) = (0x14161A, 0xFFA028);
        for eye in [vec3(0.0, 0.3, 4.0), vec3(1.0, 0.1, 0.9)] {
            let draw = |threads: usize, with_wires: bool| {
                let mut image = Image::new(333, 200);
                let mut renderer = Renderer::new(Arc::new(Pool::new(threads)));
                if !with_wires {
                    let at = |v: u32| mesh.positions()[v as usize];
                    for on in [false, true] {
                        renderer.overlay.extend(edges.iter().filter(|e| (e[1] < 20) == on).map(|e| Mark {
                            from: at(e[0]),
                            to: at(e[1]),
                            color: if on { bright } else { dark },
                            width: if on { 2 } else { 1 },
                        }));
                    }
                    for on in [false, true] {
                        let points = (0..mesh.positions().len() as u32).filter(|&v| (v < 20) == on);
                        let (color, width) = if on { (bright, 7) } else { (dark, 5) };
                        renderer.overlay.extend(points.map(|v| Mark::point(at(v), color, width)));
                    }
                }
                let wires = with_wires.then(|| model.wires(&highlight));
                renderer.render_edited(&[instance(&mesh)], wires.as_ref(), &camera(eye), Options::default(), None, &mut image);
                image
            };
            let wires = draw(7, true);
            assert_eq!(wires, draw(1, true), "no depende de los hilos");
            let marks = draw(2, false);
            let other = wires.pixels.iter().zip(&marks.pixels).filter(|(a, b)| a != b).count();
            // Los empates exactos entre dos píxeles pueden caer a un lado u otro.
            assert!(other <= 3, "{other}");
            assert!(wires.pixels.iter().filter(|&&p| p == bright).count() > 100);
        }
    }

    /// Una malla apretada sigue enseñando su forma debajo del alambre.
    #[test]
    fn dense_wires_do_not_hide_the_mesh() {
        let mesh = torus(1.0, 0.4, 200, 100);
        let ends: Vec<u32> = (1..=mesh.triangles().len() as u32).map(|i| i * 3).collect();
        let edges: Vec<[u32; 2]> = mesh.triangles().iter().map(|t| [t[0], t[1]]).collect();
        let model = Model {
            positions: Vec3::arrays(mesh.positions()),
            corners: mesh.triangles().as_flattened(),
            ends: &ends,
            edges: &edges,
            triangles: mesh.triangles(),
            to_world: Affine::IDENTITY.columns(),
        };
        let highlight = model.highlight(&Chosen { mode: Mode::Vertex, items: &[7] });
        let draw = |threads: usize, wired: bool| {
            let mut image = Image::new(333, 200);
            let mut renderer = Renderer::new(Arc::new(Pool::new(threads)));
            let wires = wired.then(|| model.wires(&highlight));
            let view = camera(vec3(0.0, 0.3, 4.0));
            renderer.render_edited(&[instance(&mesh)], wires.as_ref(), &view, Options::default(), None, &mut image);
            image
        };
        let light = |image: &Image| image.pixels.iter().map(|&p| u64::from(p >> 8 & 0xFF)).sum::<u64>();
        let (plain, wired) = (draw(7, false), draw(7, true));
        assert!(wired == draw(1, true), "no depende de los hilos");
        assert!(light(&wired) < light(&plain), "se nota el alambre");
        assert!(light(&wired) * 4 > light(&plain) * 3, "y se ve la malla");
    }

    #[test]
    fn mesh_behind_camera_is_not_drawn() {
        assert_eq!(render(&cube(1.0), &camera(vec3(0.0, 0.0, -5.0)), 2, false).1.drawn, 0);
    }

    #[test]
    fn nearest_surface_wins_in_any_order() {
        let positions = vec![
            vec3(-9.0, -9.0, 0.0),
            vec3(9.0, -9.0, 0.0),
            vec3(0.0, 9.0, 0.0),
            vec3(-9.0, -9.0, -1.0),
            vec3(9.0, -9.0, -3.0),
            vec3(0.0, 9.0, -1.0),
        ];
        let camera = camera(vec3(0.0, 0.0, 2.0));
        let mesh = |t: Vec<[u32; 3]>| Mesh::new(positions.clone(), t).unwrap();
        let near_only = render(&mesh(vec![[0, 1, 2]]), &camera, 1, false).0;
        assert_eq!(render(&mesh(vec![[0, 1, 2], [3, 4, 5]]), &camera, 1, false).0, near_only);
        assert_eq!(render(&mesh(vec![[3, 4, 5], [0, 1, 2]]), &camera, 1, false).0, near_only);
    }

    /// Rehacer solo los cuadros del mapa de sombras que toca lo que se mueve da la misma
    /// imagen que hacerlo entero.
    #[test]
    fn moving_shadows_match_a_whole_map() {
        let (block, ring) = (cube(0.5), torus(0.4, 0.15, 40, 20));
        let world = World { sun_azimuth: 0.6, sun_elevation: 0.7, sun_strength: 3.0, sky_strength: 1.0, sky: 0, haze: 1.0, rest: [0.0; 3], lens: Default::default() };
        let pool = Arc::new(Pool::new(4));
        let mut kept = Renderer::new(pool.clone());
        let eye = camera(vec3(0.0, 0.5, 9.0));
        let shine = Shine { style: Style::Material, world: Some(world), pass: 0, creases: false };
        let mut last = Image::new(1, 1);
        for step in 0..24 {
            let turn = step as f32 * 0.7;
            let at = |mesh, x: f32, y: f32, z: f32| {
                let mut i = instance(mesh);
                i.transform.t = vec3(x, y, z);
                i
            };
            let mut all: Vec<Instance> = (0..9).map(|i| at(&block, (i % 3) as f32 * 3.0 - 3.0, (i / 3) as f32 * 3.0 - 3.0, 0.0)).collect();
            all.push(at(&ring, turn.cos() * 2.0, turn.sin() * 2.0, 0.4));
            // Alguno aparece, otro desaparece, y a veces no cambia nada.
            if step % 5 > 2 {
                all.insert(4, at(&block, 1.0, turn.sin(), 0.4));
            }
            if step % 7 == 6 {
                all.remove(0);
            }
            let (mut one, mut two) = (Image::new(333, 200), Image::new(333, 200));
            kept.render_edited(&all, None, &eye, Options::default(), Some(&shine), &mut one);
            Renderer::new(pool.clone()).render_edited(&all, None, &eye, Options::default(), Some(&shine), &mut two);
            assert!(one.pixels() == two.pixels(), "paso {step}");
            assert!(step == 0 || one.pixels() != last.pixels());
            last = one;
        }
    }
}
