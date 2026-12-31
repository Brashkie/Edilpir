//! Cómo se empieza y cómo no se pierde nada: la pantalla de inicio, los últimos proyectos y
//! las copias que se guardan solas.
//!
//! La ventana es del núcleo (`crates/kernels/native/welcome.zig`).

use super::panels::{Menu, Text};
use super::{Editor, shelf};
use crate::{demo_scene, file_name, instances, new_scene};
use edilpir_geometry::{Mesh, cube, cylinder, plane, sphere, torus};
use edilpir_kernels::render::blend;
use edilpir_kernels::tasks::Pool;
use edilpir_math::{Vec3, vec3};
use edilpir_raster::{Camera, Image, Options, Renderer, Shine, Style};
use edilpir_scene::{Document, Pattern, Physics, PhysicsKind, Role, RoleKind, Scene, Sky};
use edilpir_platform::{Font, rasterize_font};
use edilpir_ui::Canvas;
use std::collections::HashSet;
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime};

/// Lo que mide una miniatura.
const THUMB: (usize, usize) = (128, 72);
/// Los que se recuerdan; se enseñan los que caben.
const MOST: usize = 12;
/// Cada cuánto se guarda una copia, si algo ha cambiado.
pub(super) const EVERY: Duration = Duration::from_secs(60);
/// Veces que se dibuja la imagen de arriba, para que quede suave.
const PASSES: u32 = 16;

#[repr(C)]
struct Row {
    name: Text,
    place: Text,
    when: Text,
    pixels: *const u32,
}

#[repr(C)]
pub(super) struct Page {
    picture: *const u32,
    size: [i32; 2],
    recents: *const Row,
    count: usize,
    rescue: Text,
    rescued: Text,
    others: u32,
    pub always: bool,
}

unsafe extern "C" {
    fn edilpir_welcome_size(text: i32, width: i32, height: i32, out: *mut [i32; 2]);
}

struct Recent {
    path: PathBuf,
    words: [String; 3],
    pixels: Vec<u32>,
}

/// Una copia de algo que no llegó a guardarse.
struct Lost {
    /// La copia; el sitio del proyecto va al lado.
    copy: PathBuf,
    path: Option<PathBuf>,
    words: [String; 2],
    time: SystemTime,
}

impl Start {
    pub fn folder(&self) -> Option<&Path> {
        self.folder.as_deref()
    }
}

#[derive(Default)]
pub(super) struct Start {
    /// Dónde se guarda todo esto. Sin ella no se guarda nada.
    folder: Option<PathBuf>,
    pub always: bool,
    recents: Vec<Recent>,
    lost: Vec<Lost>,
    guard: Option<Guard>,
    /// Proyecto al que le falta la miniatura.
    due: Option<PathBuf>,
    banner: Option<Banner>,
    rows: Vec<Row>,
}

// Los punteros de `rows` solo se siguen durante la llamada para la que se acaban de escribir.
// SAFETY: por eso da igual en qué hilo esté.
unsafe impl Send for Start {}

// ------------------------------------------------------------------- las copias

enum Note {
    /// Lo último que hay, que se escribirá cuando toque.
    Keep(Scene, Option<PathBuf>),
    /// Lo mismo ahora, y después borrar otras copias, que ya no hacen falta.
    Take(Scene, Option<PathBuf>, Vec<PathBuf>),
    /// No hay nada que perder.
    Forget,
}

/// Guarda copias en otro hilo, sin que se note.
struct Guard {
    notes: Option<Sender<Note>>,
    worker: Option<JoinHandle<()>>,
    /// Lo último que se le ha dado.
    sent: Option<Scene>,
    trouble: Arc<Mutex<Option<String>>>,
}

/// Los archivos que acompañan a una copia: el sitio del proyecto, y el que está bloqueado
/// mientras quien la escribe sigue abierto.
fn beside(copy: &Path) -> [PathBuf; 2] {
    [copy.with_extension("txt"), copy.with_extension("vivo")]
}

fn forget(copy: &Path) {
    let _ = fs::remove_file(copy);
    for other in beside(copy) {
        let _ = fs::remove_file(other);
    }
}

impl Guard {
    fn new(folder: &Path, every: Duration) -> Result<Guard, String> {
        let fail = |e: std::io::Error| format!("No se podrán guardar copias: {e}");
        fs::create_dir_all(folder).map_err(fail)?;
        let now = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).unwrap_or_default();
        let copy = folder.join(format!("{}-{}.edil", std::process::id(), now.as_nanos()));
        let mark = File::create(&beside(&copy)[1]).map_err(fail)?;
        mark.try_lock().map_err(|e| fail(e.into()))?;
        let (notes, inbox) = channel();
        let trouble = Arc::new(Mutex::new(None));
        let told = trouble.clone();
        let work = move || {
            attend(&inbox, &copy, every, &told);
            // Cerrado como es debido: no queda nada que recuperar.
            drop(mark);
            forget(&copy);
        };
        let worker = std::thread::Builder::new().name("copias".into()).spawn(work).map_err(fail)?;
        Ok(Guard { notes: Some(notes), worker: Some(worker), sent: None, trouble })
    }

    fn tell(&self, note: Note) {
        if let Some(notes) = &self.notes {
            let _ = notes.send(note);
        }
    }

    fn close(&mut self) {
        self.notes = None;
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

fn attend(inbox: &Receiver<Note>, copy: &Path, every: Duration, trouble: &Mutex<Option<String>>) {
    let mut waiting: Option<(Scene, Option<PathBuf>)> = None;
    let mut next = Instant::now() + every;
    let write = |scene: &Scene, path: &Option<PathBuf>| {
        let start = Instant::now();
        let place = path.as_ref().and_then(|p| p.to_str()).unwrap_or_default();
        let done = fs::write(&beside(copy)[0], place).map_err(|e| e.to_string()).and_then(|()| edilpir_scene::save(scene, copy));
        if let (Err(error), Ok(mut trouble)) = (&done, trouble.lock()) {
            *trouble = Some(format!("No se pudo guardar la copia: {error}"));
        }
        // Una escena enorme no debe tener el disco siempre ocupado.
        (done.is_ok(), Instant::now() + every.max(start.elapsed() * 20))
    };
    loop {
        let note = if waiting.is_some() { inbox.recv_timeout(next.saturating_duration_since(Instant::now())) } else { inbox.recv().map_err(|_| RecvTimeoutError::Disconnected) };
        match note {
            Ok(Note::Keep(scene, path)) => waiting = Some((scene, path)),
            Ok(Note::Take(scene, path, old)) => {
                let (done, after) = write(&scene, &path);
                (waiting, next) = (None, after);
                if done {
                    old.iter().for_each(|copy| forget(copy));
                }
            }
            Ok(Note::Forget) => {
                waiting = None;
                let _ = fs::remove_file(copy);
            }
            Err(RecvTimeoutError::Timeout) => {
                if let Some((scene, path)) = waiting.take() {
                    next = write(&scene, &path).1;
                }
            }
            Err(RecvTimeoutError::Disconnected) => return,
        }
    }
}

/// Las copias de programas que ya no están abiertos, la más nueva primero.
fn find_lost(folder: &Path) -> Vec<Lost> {
    let mut all = Vec::new();
    for entry in fs::read_dir(folder).into_iter().flatten().flatten() {
        let file = entry.path();
        let copy = file.with_extension("edil");
        let [place, mark] = beside(&copy);
        if file == mark {
            // De uno que se cerró sin llegar a guardar ninguna.
            if !copy.exists() && File::open(&mark).is_ok_and(|f| f.try_lock().is_ok()) {
                forget(&copy);
            }
        } else if file == copy {
            // Si está bloqueado, su dueño sigue abierto.
            if File::open(&mark).is_ok_and(|f| f.try_lock().is_err()) {
                continue;
            }
            let Ok(time) = entry.metadata().and_then(|m| m.modified()) else { continue };
            let path = fs::read_to_string(place).ok().filter(|p| !p.is_empty()).map(PathBuf::from);
            let name = path.as_deref().map_or("Sin título".into(), file_name);
            all.push(Lost { copy, path, words: [name, ago(time)], time });
        }
    }
    all.sort_by_key(|l| std::cmp::Reverse(l.time));
    all
}

/// Cuánto hace de algo.
fn ago(time: SystemTime) -> String {
    let minutes = time.elapsed().unwrap_or_default().as_secs() / 60;
    match minutes {
        0 => "ahora mismo".into(),
        1..60 => format!("hace {minutes} min"),
        60..1440 => format!("hace {} h", minutes / 60),
        1440..2880 => "ayer".into(),
        _ => format!("hace {} días", minutes / 1440),
    }
}

// ------------------------------------------------------------------- los últimos

fn read_paths(folder: &Path) -> Vec<PathBuf> {
    let text = fs::read_to_string(folder.join("recientes.txt")).unwrap_or_default();
    text.lines().filter(|l| !l.is_empty()).take(MOST).map(PathBuf::from).collect()
}

/// El archivo de la miniatura de un proyecto: su nombre sale de dónde está.
fn picture_of(folder: &Path, path: &Path) -> PathBuf {
    let hash = path.to_string_lossy().bytes().fold(0xCBF29CE484222325u64, |h, b| (h ^ b as u64).wrapping_mul(0x100000001B3));
    folder.join("miniaturas").join(format!("{hash:016x}.mini"))
}

/// La vista a tamaño de miniatura: cada punto es la media de los que tapa.
fn shrink(view: &Image) -> Vec<u32> {
    let (w, h) = (view.width(), view.height());
    // El trozo más grande con su forma, en el centro.
    let tall = h.min(w * THUMB.1 / THUMB.0);
    let wide = tall * THUMB.0 / THUMB.1;
    let (left, top) = ((w - wide) / 2, (h - tall) / 2);
    let mut out = Vec::with_capacity(THUMB.0 * THUMB.1);
    for y in 0..THUMB.1 {
        let rows = top + y * tall / THUMB.1..(top + (y + 1) * tall / THUMB.1).max(top + y * tall / THUMB.1 + 1);
        for x in 0..THUMB.0 {
            let from = left + x * wide / THUMB.0;
            let columns = from..(left + (x + 1) * wide / THUMB.0).max(from + 1);
            let (mut sum, mut n) = ([0u32; 3], 0);
            for row in rows.clone() {
                for p in &view.pixels()[row * w..][columns.clone()] {
                    (0..3).for_each(|i| sum[i] += p >> (i * 8) & 255);
                    n += 1;
                }
            }
            out.push((sum[0] / n) | ((sum[1] / n) << 8) | ((sum[2] / n) << 16));
        }
    }
    out
}

// ------------------------------------------------------------- la imagen de arriba

/// Se va dibujando sola mientras se ve.
struct Banner {
    scene: Scene,
    /// Solo mientras le queda por dibujar: ocupa mucho más que el resultado.
    renderer: Option<Renderer>,
    pool: Arc<Pool>,
    size: (usize, usize),
    image: Image,
    /// Lo mismo, con el nombre encima.
    signed: Vec<u32>,
    font: Font,
    sums: Vec<[u16; 4]>,
    passes: u32,
}

impl Banner {
    fn new(pool: Arc<Pool>) -> Banner {
        let mut scene = Scene::default();
        scene.world.sky = Sky::Air;
        (scene.world.sun_azimuth, scene.world.sun_elevation) = (-1.15, 0.2);
        let floor = scene.add("Suelo", Arc::new(plane(900.0)), false);
        (floor.material.color, floor.material.roughness) = ([0.16, 0.17, 0.2], 0.22);
        let ball = |size: f32| Arc::new(sphere(size, 96, 48));
        type Piece = (&'static str, Arc<Mesh>, f32, f32, f32);
        let pieces: [Piece; 11] = [
            ("Metal azul", ball(0.42), -4.75, 0.42, 1.0),
            ("Esmalte", ball(0.8), -3.6, 0.8, -0.3),
            ("Cromo", ball(0.36), -2.65, 0.36, 1.3),
            ("Oro", Arc::new(torus(0.8, 0.3, 128, 64)), -1.6, 0.3, 0.2),
            ("Porcelana", ball(0.45), -1.6, 0.75, 0.2),
            ("Cristal", ball(0.5), -0.25, 0.5, 1.2),
            ("Metal rojo", Arc::new(torus(0.62, 0.24, 128, 64)), 0.75, 0.86, -0.5),
            ("Plástico amarillo", Arc::new(cube(0.9)), 2.1, 0.45, 0.3),
            ("Esmeralda", ball(0.4), 3.05, 0.4, 1.3),
            ("Cobre", ball(0.9), 3.95, 0.9, -0.6),
            ("Plástico azul", ball(0.34), 5.05, 0.34, 0.9),
        ];
        for (name, mesh, x, y, z) in pieces {
            let smooth = name != "Plástico amarillo";
            let object = scene.add(name, mesh, smooth);
            object.transform.position = vec3(x, y, z);
            shelf::dress(object, name);
            match name {
                "Metal rojo" => object.transform.rotation = vec3(1.45, 0.0, 0.35),
                "Plástico amarillo" => object.transform.rotation.y = 0.6,
                _ => {}
            }
        }
        Banner { scene, renderer: None, pool, size: (0, 0), image: Image::default(), signed: Vec::new(), font: Font::default(), sums: Vec::new(), passes: 0 }
    }

    /// Devuelve si aún le queda.
    fn draw(&mut self, text: usize, (w, h): (usize, usize)) -> bool {
        if self.size != (w, h) {
            (self.size, self.passes) = ((w, h), 0);
        }
        if self.passes >= PASSES || w * h == 0 {
            return false;
        }
        self.passes += 1;
        if (self.image.width(), self.image.height()) != (w, h) {
            self.image.resize(w, h);
        }
        let forward = vec3(0.0, -0.13, -1.0).normalized();
        let right = vec3(1.0, 0.0, 0.0);
        // Que se vea siempre lo mismo de ancho.
        let half = 0.47 * h as f32 / w as f32;
        let camera = Camera { eye: vec3(0.1, 2.35, 11.5), right, up: right.cross(forward), forward, tan_half_fov: half, near: 0.05 };
        let list = instances(&self.scene, &HashSet::new(), &self.pool);
        let shine = Shine { style: Style::Material, world: Some(edilpir_pathtrace::world(&self.scene)), pass: self.passes, creases: true };
        let renderer = self.renderer.get_or_insert_with(|| Renderer::new(self.pool.clone()));
        renderer.render_edited(&list, None, &camera, Options::default(), Some(&shine), &mut self.image);
        blend(&mut self.sums, self.image.pixels_mut(), self.passes);
        // Más oscuro por abajo, para que se lea.
        let tall = (text * 5).min(h);
        self.signed.clear();
        self.signed.extend_from_slice(self.image.pixels());
        for (i, row) in self.signed[(h - tall) * w..].chunks_mut(w).enumerate() {
            let keep = 256 - (i * 190 / tall) as u32;
            row.iter_mut().for_each(|p| *p = ((((*p & 0xFF00FF) * keep) >> 8) & 0xFF00FF) | ((((*p & 0xFF00) * keep) >> 8) & 0xFF00));
        }
        let size = text * 5 / 2;
        if self.font.height != size {
            self.font = rasterize_font(size);
        }
        let mut canvas = Canvas::new(&mut self.signed, w, h);
        canvas.text(&self.font, text as i32, h as i32 - (size + text / 2) as i32, w as i32, "Edilpir", 0xFFFFFF);
        if self.passes == PASSES {
            (self.renderer, self.image, self.sums) = (None, Image::default(), Vec::new());
        }
        self.passes < PASSES
    }
}

/// Un fondo que sube por detrás en curva, como el de un estudio.
fn sweep(half: f32) -> Mesh {
    let mut line = vec![(half * 0.8, 0.0)];
    let (radius, back) = (half * 0.45, -half * 0.55);
    for i in 0..=16 {
        let (sin, cos) = (i as f32 / 16.0 * std::f32::consts::FRAC_PI_2).sin_cos();
        line.push((back - radius * sin, radius * (1.0 - cos)));
    }
    line.push((back - radius, half * 1.5));
    let points = line.iter().flat_map(|&(z, y)| [vec3(-half, y, z), vec3(half, y, z)]).collect();
    let strips = (0..line.len() as u32 - 1).flat_map(|i| [[i * 2, i * 2 + 1, i * 2 + 3], [i * 2, i * 2 + 3, i * 2 + 2]]).collect();
    Mesh::new(points, strips).expect("sus puntos existen")
}

/// Fondo y tres focos alrededor de lo que se quiera enseñar.
fn studio() -> Scene {
    let mut scene = Scene::default();
    (scene.world.sun_strength, scene.world.sky_strength) = (0.0, 0.06);
    let back = scene.add("Fondo", Arc::new(sweep(9.0)), true);
    (back.material.color, back.material.roughness) = ([0.7; 3], 0.8);
    let model = scene.add("Modelo", Arc::new(sphere(0.9, 128, 64)), true);
    model.transform.position.y = 0.9;
    shelf::dress(model, "Porcelana");
    let lights = [
        ("Foco principal", (-2.8, 3.2, 2.6), 1.6, [1.0, 0.95, 0.88], 34.0),
        ("Foco de relleno", (3.2, 2.2, 2.4), 1.6, [0.82, 0.9, 1.0], 13.0),
        ("Contraluz", (0.8, 4.0, -2.4), 1.0, [1.0; 3], 40.0),
    ];
    for (name, (x, y, z), size, color, strength) in lights {
        let light = scene.add(name, Arc::new(plane(size * 0.5)), false);
        light.transform.position = vec3(x, y, z);
        // Mirando al modelo: su cara es la de arriba.
        let to = (vec3(0.0, 0.9, 0.0) - light.transform.position).normalized();
        light.transform.rotation = vec3(to.y.clamp(-1.0, 1.0).acos(), to.x.atan2(to.z), 0.0);
        (light.material.color, light.material.emission) = (color, strength);
    }
    scene
}

/// Un juego pequeño: hay que recoger las monedas y llegar al aro. Lo que hace cada cosa se
/// ha elegido en la página «Juego», sin programar nada.
fn playground() -> Scene {
    let mut scene = new_scene();
    // Colores lisos y suelo de cuadros de un metro: se ve bien lo que mide cada cosa.
    let colors = [("Hueso", [0.80, 0.78, 0.74]), ("Pizarra", [0.36, 0.42, 0.50]), ("Turquesa", [0.10, 0.48, 0.50]), ("Naranja", [0.90, 0.38, 0.08])];
    let mut add = |name: &str, mesh: Mesh, smooth: bool, at: Vec3, size: Vec3, dress: &str, kind: PhysicsKind| {
        let o = scene.add(name, Arc::new(mesh), smooth);
        (o.transform.position, o.transform.scale) = (at, size);
        shelf::dress(o, dress);
        if let Some((_, color)) = colors.iter().find(|c| c.0 == dress) {
            (o.material.color, o.material.roughness) = (*color, 0.6);
        }
        if kind != PhysicsKind::None {
            o.physics = Physics::new(kind);
        }
        o.id
    };
    use PhysicsKind::{None as Still, Solid, Wall};
    let one = Vec3::ONE;
    let floor = add("Suelo", plane(24.0), false, Vec3::ZERO, one, "Hueso", Wall);
    // Escalera a una plataforma, y rampa por el otro lado.
    for i in 0..6 {
        let tall = 0.25 * (i + 1) as f32;
        add("Peldaño", cube(1.0), false, vec3(-4.0, tall * 0.5, -1.0 - 0.4 * i as f32), vec3(2.4, tall, 0.4), "Pizarra", Wall);
    }
    add("Plataforma", cube(1.0), false, vec3(-4.0, 0.75, -5.2), vec3(4.0, 1.5, 4.0), "Pizarra", Wall);
    let ramp = add("Rampa", cube(1.0), false, vec3(0.7, 0.65, -5.2), vec3(5.6, 0.2, 2.4), "Turquesa", Wall);
    // Muros para saltar y rodear.
    for (x, z, w, d) in [(5.0, 1.0, 0.4, 5.0), (3.0, 3.6, 4.4, 0.4), (-6.5, 4.0, 3.0, 0.4)] {
        add("Muro", cube(1.0), false, vec3(x, 0.45, z), vec3(w, 0.9, d), "Pizarra", Wall);
    }
    // Una pila de cajas y unas pelotas.
    for (row, count) in [(0, 4), (1, 3), (2, 2), (3, 1)] {
        for i in 0..count {
            let x = 1.2 + (i as f32 - (count - 1) as f32 * 0.5) * 0.66;
            add("Caja", cube(0.62), false, vec3(x, 0.31 + 0.62 * row as f32, -1.6), one, "Naranja", Solid);
        }
    }
    let balls = [("Plástico rojo", -1.6, 1.0), ("Plástico azul", -2.4, 2.2), ("Plástico amarillo", -0.9, -2.6), ("Plástico verde", 3.4, 0.6)];
    for (dress, x, z) in balls {
        add("Pelota", sphere(0.35, 48, 24), true, vec3(x, 0.35, z), one, dress, Solid);
    }
    // Al otro lado de las brasas está el aro; una plataforma va y viene.
    add("Isla", cube(1.0), false, vec3(-4.0, 0.75, -12.1), vec3(3.4, 1.5, 3.2), "Pizarra", Wall);
    let lift = add("Plataforma móvil", cube(1.0), false, vec3(-4.0, 1.4, -8.1), vec3(1.8, 0.2, 1.6), "Turquesa", Wall);
    let embers = add("Brasas", cube(1.0), false, vec3(-4.0, 0.04, -8.85), vec3(4.0, 0.08, 3.2), "Brasa", Still);
    let goal = add("Aro", torus(0.95, 0.12, 64, 24), true, vec3(-4.0, 2.55, -12.4), one, "Oro", Still);
    let spring = add("Trampolín", cylinder(0.7, 0.16, 40), true, vec3(6.0, 0.08, -7.0), one, "Plástico verde", Wall);
    let coins = [(-4.0, 2.2, -5.2), (0.9, 1.6, -5.2), (3.0, 0.7, 2.2), (-5.5, 0.7, 5.6), (6.0, 0.7, -3.4), (6.0, 2.4, -7.0), (6.0, 3.5, -7.0), (-2.4, 0.7, -10.6)]
        .map(|(x, y, z)| add("Moneda", cylinder(0.24, 0.06, 40), true, vec3(x, y, z), one, "Oro", Still));
    // El personaje mira hacia +Z y lo demás cuelga de su cuerpo.
    let body = add("Personaje", sphere(0.5, 64, 32), true, vec3(0.0, 0.8, 4.6), vec3(0.66, 0.92, 0.62), "Plástico blanco", Still);
    let limbs = [-1.0f32, 1.0].map(|side| {
        let leg = add("Pierna", sphere(0.5, 32, 24), true, vec3(0.16 * side, 0.3, 4.6), vec3(0.17, 0.5, 0.18), "Plástico negro", Still);
        let foot = add("Bota", sphere(0.5, 32, 16), true, vec3(0.16 * side, 0.08, 4.65), vec3(0.23, 0.16, 0.36), "Plástico azul", Still);
        let arm = add("Brazo", sphere(0.5, 32, 24), true, vec3(0.4 * side, 0.82, 4.6), vec3(0.15, 0.5, 0.16), "Plástico blanco", Still);
        let hand = add("Mano", sphere(0.09, 32, 16), true, vec3(0.41 * side, 0.57, 4.61), one, "Plástico azul", Still);
        [(leg, foot), (arm, hand)]
    });
    let parts = [
        add("Cabeza", sphere(0.34, 64, 32), true, vec3(0.0, 1.38, 4.6), one, "Plástico blanco", Still),
        add("Visera", sphere(0.27, 48, 24), true, vec3(0.0, 1.4, 4.73), vec3(1.0, 0.72, 1.0), "Plástico negro", Still),
        add("Cinturón", torus(0.3, 0.045, 48, 16), true, vec3(0.0, 0.72, 4.6), vec3(1.02, 1.0, 0.96), "Plástico azul", Still),
        add("Antena", cylinder(0.018, 0.26, 12), true, vec3(0.0, 1.82, 4.6), one, "Acero", Still),
        add("Luz", sphere(0.05, 24, 12), true, vec3(0.0, 1.97, 4.6), one, "Neón azul", Still),
    ];
    if let Some(o) = scene.get_mut(floor) {
        (o.material.pattern, o.material.second, o.material.pattern_scale) = (Pattern::Checker, [0.62, 0.61, 0.59], 1.0);
    }
    if let Some(o) = scene.get_mut(ramp) {
        o.transform.rotation.z = -0.271;
    }
    for id in coins.into_iter().chain([goal]) {
        if let Some(o) = scene.get_mut(id) {
            o.transform.rotation.x = std::f32::consts::FRAC_PI_2;
        }
    }
    let roles = [
        (goal, Role::new(RoleKind::Goal)),
        (spring, Role::new(RoleKind::Spring)),
        (embers, Role::new(RoleKind::Danger)),
        (lift, Role { axis: 2, amount: -1.6, speed: 5.0, ..Role::new(RoleKind::Shuttle) }),
    ];
    for (id, role) in roles.into_iter().chain(coins.map(|c| (c, Role::new(RoleKind::Treasure)))) {
        if let Some(o) = scene.get_mut(id) {
            o.role = role;
        }
    }
    for part in parts {
        scene.set_parent(part, Some(body));
    }
    for (limb, end) in limbs.into_iter().flatten() {
        scene.set_parent(end, Some(limb));
        scene.set_parent(limb, Some(body));
    }
    scene
}

impl Editor {
    /// Recuerda los últimos proyectos y guarda copias en una carpeta. La primera vez busca
    /// también las que quedaran de otro día.
    pub(super) fn keep_in(&mut self, folder: PathBuf, every: Duration) {
        let copies = folder.join("copias");
        self.start.lost = find_lost(&copies);
        match Guard::new(&copies, every) {
            Ok(guard) => self.start.guard = Some(guard),
            Err(error) => self.message = error,
        }
        self.start.folder = Some(folder);
    }

    /// Enseña la pantalla de inicio si toca: siempre que se quiera, o si hay algo que
    /// recuperar.
    pub fn greet(&mut self, opened: bool) {
        if !self.start.lost.is_empty() || (self.start.always && !opened) {
            self.welcome();
        }
    }

    pub(super) fn welcome(&mut self) {
        let Some(folder) = &self.start.folder else { return self.shell.open(Menu::Welcome, (0, 0)) };
        let known = |path: PathBuf| {
            let time = fs::metadata(&path).ok()?.modified().ok()?;
            let place = path.parent().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
            let bytes = fs::read(picture_of(folder, &path)).unwrap_or_default();
            let pixels: Vec<u32> = bytes.as_chunks().0.iter().map(|b| u32::from_le_bytes(*b)).collect();
            let pixels = if pixels.len() == THUMB.0 * THUMB.1 { pixels } else { Vec::new() };
            Some(Recent { words: [file_name(&path), place, ago(time)], path, pixels })
        };
        self.start.recents = read_paths(folder).into_iter().filter_map(known).collect();
        self.shell.open(Menu::Welcome, (0, 0));
    }

    /// Lo que enseña la pantalla. Los punteros valen hasta que se vuelva a llamar o cambie
    /// `start`.
    pub(super) fn page(&mut self, text: usize, (w, h): (usize, usize)) -> (Page, bool) {
        let start = &mut self.start;
        let mut size = [0; 2];
        let mut again = false;
        if self.shell.menu == Menu::Welcome {
            // SAFETY: escribe dos números en `size`.
            unsafe { edilpir_welcome_size(text as i32, w as i32, h as i32, &mut size) };
            let banner = start.banner.get_or_insert_with(|| Banner::new(self.pool.clone()));
            again = banner.draw(text, (size[0] as usize, size[1] as usize));
        } else {
            start.banner = None;
        }
        let row = |r: &Recent| Row {
            name: r.words[0].as_str().into(),
            place: r.words[1].as_str().into(),
            when: r.words[2].as_str().into(),
            pixels: if r.pixels.is_empty() { std::ptr::null() } else { r.pixels.as_ptr() },
        };
        start.rows = start.recents.iter().map(row).collect();
        let lost = start.lost.first();
        let page = Page {
            picture: start.banner.as_ref().filter(|b| !b.signed.is_empty()).map_or(std::ptr::null(), |b| b.signed.as_ptr()),
            size,
            recents: start.rows.as_ptr(),
            count: start.rows.len(),
            rescue: lost.map_or(Text::NONE, |l| l.words[0].as_str().into()),
            rescued: lost.map_or(Text::NONE, |l| l.words[1].as_str().into()),
            others: start.lost.len().saturating_sub(1) as u32,
            always: start.always,
        };
        (page, again)
    }

    pub(super) fn recent(&self, which: u32) -> Option<PathBuf> {
        self.start.recents.get(which as usize).map(|r| r.path.clone())
    }

    /// Una escena nueva de las de la pantalla de inicio, en su orden.
    pub fn begin(&mut self, which: u32) {
        let mut scene = match which {
            2 => studio(),
            6 => playground(),
            7 => demo_scene(),
            _ => new_scene(),
        };
        let mut chosen = None;
        match which {
            0 | 4 => {
                let block = scene.add("Cubo", Arc::new(cube(1.0)), false);
                block.transform.position.y = 0.5;
                chosen = Some(block.id);
            }
            3 => {
                let clay = scene.add("Barro", Arc::new(sphere(1.0, 192, 96)), true);
                clay.transform.position.y = 1.0;
                shelf::dress(clay, "Arcilla");
                chosen = Some(clay.id);
            }
            6 => chosen = scene.objects.iter().find(|o| &*o.name == "Personaje").map(|o| o.id),
            _ => {}
        }
        self.replace(scene, None);
        self.document.select(chosen);
        self.strip.open = matches!(which, 4 | 5);
        self.graph.open = false;
        match which {
            2 => {
                self.set_style(Style::Material);
                let model = self.document.scene.objects.iter().filter(|o| &*o.name == "Modelo");
                self.orbit.focus(Scene::bounds(model));
                // De frente, con el fondo detrás.
                self.orbit.rotate(75.0, -28.0);
                self.orbit.zoom(-3.0);
                self.message = "Cambia el modelo por lo tuyo. Con Z se ve con toda su luz".into();
            }
            3 => self.toggle_sculpt(),
            4 => self.message = "Mueve el cubo, pulsa I para poner una clave y ve a otro fotograma".into(),
            6 => {
                self.set_style(Style::Material);
                self.orbit.follow([0.0, 1.2, 2.0, 9.0, 0.45, 0.42]);
                self.message = "Pulsa F5 para jugar: coge las monedas y llega al aro. Esc vuelve al editor".into();
            }
            5 => self.message = "Suelta aquí vídeos, imágenes y sonidos".into(),
            _ => {}
        }
    }

    /// Tira las copias que haya.
    pub(super) fn discard_rescue(&mut self) {
        self.start.lost.drain(..).for_each(|l| forget(&l.copy));
        self.message = "Copias descartadas".into();
    }

    /// Abre la copia más nueva.
    pub fn rescue(&mut self) {
        if self.start.lost.is_empty() {
            return;
        }
        let lost = self.start.lost.remove(0);
        match edilpir_scene::load(&lost.copy) {
            Ok(scene) => {
                if let Some(guard) = &mut self.start.guard {
                    // La vieja se borra cuando ya haya otra.
                    guard.tell(Note::Take(scene.clone(), lost.path.clone(), vec![lost.copy]));
                    guard.sent = Some(scene.clone());
                }
                self.replace(scene.clone(), lost.path);
                self.document = Document::unsaved(scene);
                self.message = "Recuperado. Guárdalo para no perderlo".into();
            }
            Err(error) => {
                self.message = format!("No se pudo recuperar: {error}");
                self.start.lost.push(lost);
            }
        }
    }

    /// Pone un proyecto el primero de los últimos.
    pub fn note_file(&mut self, path: &Path) {
        let Some(folder) = &self.start.folder else { return };
        let path = std::path::absolute(path).unwrap_or(path.to_owned());
        // Se guardan como texto, uno por línea.
        if path.to_str().is_none_or(|p| p.contains(['\n', '\r'])) {
            return;
        }
        // Otra ventana ha podido añadir los suyos.
        let mut all = read_paths(folder);
        all.retain(|p| *p != path);
        all.insert(0, path.clone());
        for old in all.split_off(MOST.min(all.len())) {
            let _ = fs::remove_file(picture_of(folder, &old));
        }
        let text: String = all.iter().map(|p| format!("{}\n", p.display())).collect();
        // Si no se puede, no salen, y nada más.
        let _ = fs::create_dir_all(folder);
        let _ = fs::write(folder.join("recientes.txt"), text);
        self.start.due = Some(path);
    }

    /// Al final de cada fotograma: da lo que ha cambiado a quien guarda las copias, y hace la
    /// miniatura que falte cuando la vista ya está suave.
    pub(super) fn keep_safe(&mut self) {
        if let Some(path) = self.start.due.take_if(|_| self.soft.count >= 6 || self.is_live)
            && let Some(folder) = &self.start.folder
            && self.view.width() >= THUMB.0
            && self.view.height() >= THUMB.1
        {
            let file = picture_of(folder, &path);
            let bytes: Vec<u8> = shrink(&self.view).iter().flat_map(|p| p.to_le_bytes()).collect();
            let _ = file.parent().map(fs::create_dir_all);
            let _ = fs::write(file, bytes);
        }
        let Some(guard) = &mut self.start.guard else { return };
        if let Some(trouble) = guard.trouble.lock().ok().and_then(|mut t| t.take()) {
            self.message = trouble;
        }
        // A medio arrastrar cambia en cada fotograma.
        if self.input.is_dragging() || self.modal.is_some() || self.press.is_some() {
            return;
        }
        if !self.document.has_unsaved_changes() {
            if guard.sent.take().is_some() {
                guard.tell(Note::Forget);
            }
        } else if guard.sent.as_ref().is_none_or(|s| !s.saves_like(&self.document.scene)) {
            guard.tell(Note::Keep(self.document.scene.clone(), self.path.clone()));
            guard.sent = Some(self.document.scene.clone());
        }
    }

    /// Al cerrar como es debido, sin nada que recuperar.
    pub fn leave(&mut self) {
        if let Some(mut guard) = self.start.guard.take() {
            guard.close();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn folder(name: &str) -> PathBuf {
        let folder = std::env::temp_dir().join(format!("edilpir-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&folder);
        folder
    }

    fn wait(what: &str, ready: impl Fn() -> bool) {
        let start = Instant::now();
        while !ready() {
            assert!(start.elapsed() < Duration::from_secs(20), "{what}");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    #[test]
    fn what_was_not_saved_comes_back() {
        let folder = folder("copias");
        let copies = folder.join("copias");
        let quick = Duration::from_millis(1);
        let mut first = Editor::new(new_scene());
        first.keep_in(folder.clone(), quick);
        first.draw(400, 300, 1.0);
        assert!(first.start.guard.as_ref().unwrap().sent.is_none(), "sin cambios no hay copia");
        first.add("Perdido", cube(1.0), false, 0.0);
        first.path = Some("sitio/mío.edil".into());
        first.draw(400, 300, 1.0);
        let has = || fs::read_dir(&copies).unwrap().flatten().any(|f| f.path().extension().is_some_and(|e| e == "edil"));
        wait("no se ha guardado la copia", has);
        // Mientras sigue abierto, no es de nadie más.
        assert!(find_lost(&copies).is_empty());

        // Se cierra de golpe: nadie borra nada, y el sistema suelta el bloqueo.
        let guard = first.start.guard.take().unwrap();
        let kept: Vec<(PathBuf, Vec<u8>)> = fs::read_dir(&copies).unwrap().flatten().map(|f| f.path()).filter(|p| p.extension().is_none_or(|e| e != "vivo")).map(|p| (p.clone(), fs::read(p).unwrap())).collect();
        drop(guard);
        wait("no se ha limpiado al cerrar", || fs::read_dir(&copies).unwrap().count() == 0);
        kept.iter().for_each(|(p, bytes)| fs::write(p, bytes).unwrap());

        let mut second = Editor::new(demo_scene());
        second.keep_in(folder.clone(), Duration::from_secs(60));
        assert_eq!(second.start.lost.len(), 1);
        second.greet(true);
        assert!(second.shell.menu == Menu::Welcome, "se ofrece aunque se abra otra cosa");
        second.rescue();
        assert!(second.document.has_unsaved_changes());
        assert_eq!(second.path.as_deref(), Some(Path::new("sitio/mío.edil")));
        assert_eq!(&*second.document.scene.objects[0].name, "Perdido");
        wait("la copia vieja sigue", || !kept[0].0.exists() && has());
        second.document.mark_saved();
        second.shell.menu = Menu::None;
        second.draw(400, 300, 1.0);
        wait("lo guardado no necesita copia", || !has());
        second.leave();
        assert_eq!(fs::read_dir(&copies).unwrap().count(), 0);
        fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn the_last_projects_are_remembered() {
        let folder = folder("recientes");
        let mut e = Editor::new(demo_scene());
        e.keep_in(folder.clone(), EVERY);
        fs::create_dir_all(&folder).unwrap();
        let files: Vec<PathBuf> = (0..MOST + 2).map(|i| folder.join(format!("p{i}.edil"))).collect();
        for file in &files {
            edilpir_scene::save(&e.document.scene, file).unwrap();
            e.note_file(file);
        }
        e.note_file(&files[5]);
        (0..12).for_each(|_| {
            e.draw(640, 480, 1.0);
        });
        fs::remove_file(&files[13]).unwrap();
        e.welcome();
        let names: Vec<&str> = e.start.recents.iter().map(|r| r.words[0].as_str()).collect();
        assert_eq!(names[..3], ["p5", "p12", "p11"], "el último primero, y sin los que no están");
        assert_eq!(names.len(), MOST - 1);
        assert!(!e.start.recents[0].pixels.is_empty() && e.start.recents[1].pixels.is_empty());
        e.draw(1200, 900, 1.0);
        edilpir_ui::watch();
        e.draw(1200, 900, 1.0);
        let row = edilpir_ui::spot("reciente 0", 0).expect("se ve");
        let at = (row.x + row.w / 2, row.y + row.h / 2);
        e.draw(1200, 900, 1.0);
        e.input.mouse = at.into();
        e.input.pressed = true;
        let (.., asked) = e.draw(1200, 900, 1.0);
        assert!(matches!(asked, Some(super::super::Request::OpenPath(p)) if p == files[5]));
        e.leave();
        fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn every_beginning_works() {
        for which in 0..8 {
            let mut e = Editor::new(demo_scene());
            e.begin(which);
            e.draw(640, 480, 1.0);
            assert!(!e.document.has_unsaved_changes(), "{which}");
            assert_eq!(e.sculpt.is_some(), which == 3);
            assert_eq!(e.strip.open, matches!(which, 4 | 5));
        }
    }

    #[test]
    fn studio_lights_look_at_the_model() {
        let scene = studio();
        let model = vec3(0.0, 0.9, 0.0);
        for light in scene.objects.iter().filter(|o| o.material.emission > 0.0) {
            let up = light.transform.matrix().vector(vec3(0.0, 1.0, 0.0)).normalized();
            let to = (model - light.transform.position).normalized();
            assert!(up.dot(to) > 0.999, "{}: {up:?} {to:?}", &*light.name);
        }
        let shared: &edilpir_scene::Shared = &scene.objects[0];
        assert!(shared.base().bounds().is_some());
    }
}
