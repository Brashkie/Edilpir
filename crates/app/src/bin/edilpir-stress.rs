//! Prueba de estrés: `edilpir-stress [objetos | malla | caos | archivos | solidos | cielo | cambiar | pesos] [segundos] [semilla]`
//!
//! Sin argumentos las ejecuta todas. Termina con error si algo no se cumple.

use edilpir::{Editor, demo_scene};
use edilpir_geometry::{Mesh, Solid, cube, cylinder, sphere, torus};
use edilpir_math::{Vec3, vec3};
use edilpir_kernels::{sky::Air, tasks::Pool};
use edilpir_platform::{Button, Event, Key, Modifiers, memory_use};
use edilpir_kernels::hair::{Comb, Dab};
use edilpir_kernels::sound::Clip;
use edilpir_scene::{Clip as Piece, Sound, Curve, CurveKind, starting, Clones, Letters, Hair, Swarm, Physics, PhysicsKind, Bone, Curves, Side, Maps, Node, Pattern, Scene, Shared, Sky, Texture, WeightMode, WeightStroke, load, save, stored_png};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::time::{Duration, Instant};

const SIZE: (usize, usize) = (1440, 900);

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let which = args.first().map_or("todo", String::as_str);
    let number = |i: usize, default: u64| args.get(i).and_then(|a| a.parse().ok()).unwrap_or(default);
    let (seconds, seed) = (Duration::from_secs(number(1, 10)), number(2, 1));
    let wants = |name: &str| which == "todo" || which == name;
    if wants("objetos") {
        [1_000, 10_000, 50_000].into_iter().for_each(many_objects);
    }
    if wants("malla") {
        [1000, 3000].into_iter().for_each(big_mesh);
        [200, 700, 1400].into_iter().for_each(big_edit);
        [300, 1000].into_iter().for_each(big_sculpt);
        [300, 1000].into_iter().for_each(big_pose);
        big_weights(1000);
        [200, 700].into_iter().for_each(big_solid);
    }
    if wants("cambiar") {
        [300, 1000].into_iter().for_each(big_exchange);
    }
    if which == "pesos" {
        big_weights(1000);
    }
    if wants("caos") {
        chaos(seconds, seed);
    }
    if wants("archivos") {
        damaged_files(seconds, seed);
    }
    if wants("cielo") {
        sky_reference();
    }
    if wants("solidos") {
        endless_solids(seconds, seed);
    }
}

fn mb(bytes: usize) -> usize {
    bytes >> 20
}

/// Mediana de cinco repeticiones, en milisegundos.
fn median(mut work: impl FnMut()) -> f64 {
    let mut times = [0.0; 5].map(|_: f64| {
        let start = Instant::now();
        work();
        start.elapsed().as_secs_f64() * 1e3
    });
    times.sort_by(f64::total_cmp);
    times[2]
}

fn draw(editor: &mut Editor) {
    let (pixels, ..) = editor.draw(SIZE.0, SIZE.1, 1.0);
    assert_eq!(pixels.len(), SIZE.0 * SIZE.1);
}

fn key(editor: &mut Editor, c: char) {
    editor.event(Event::Key(Key::Char(c), Modifiers::default()));
}

fn mouse(editor: &mut Editor, x: i32, y: i32) {
    editor.event(Event::MouseMove { x, y, modifiers: Modifiers::default() });
}

fn report(editor: &mut Editor, name: &str, create: f64) {
    draw(editor);
    let view = median(|| draw(editor));
    key(editor, 'Q');
    draw(editor);
    let mut turn = 0.0;
    let four = median(|| {
        turn += 1.0;
        // En la principal: las otras tres no deben volver a dibujarse.
        mouse(editor, 900, 300);
        editor.event(Event::Wheel(turn % 2.0 - 0.5, Modifiers::default()));
        draw(editor);
    });
    key(editor, 'Q');
    let first = editor.document.scene.objects[0].id;
    editor.document.select(Some(first));
    mouse(editor, 700, 400);
    key(editor, 'G');
    let mut x = 700;
    let mut step = |editor: &mut Editor| {
        x += 7;
        mouse(editor, x, 400);
        draw(editor);
    };
    let moving = median(|| step(editor));
    editor.event(Event::Key(Key::Enter, Modifiers::default()));
    key(editor, 'V');
    let start = Instant::now();
    let mut longest: f64 = 0.0;
    loop {
        let frame = Instant::now();
        draw(editor);
        longest = longest.max(frame.elapsed().as_secs_f64() * 1e3);
        if !editor.is_preparing() {
            break;
        }
    }
    let first_render = start.elapsed().as_secs_f64() * 1e3;
    key(editor, 'G');
    let live = median(|| step(editor));
    editor.event(Event::Key(Key::Enter, Modifiers::default()));
    key(editor, 'V');

    let before = memory_use();
    for _ in 0..200 {
        editor.document.checkpoint();
        editor.document.scene.world.sun_strength += 0.01;
    }
    let history = memory_use().saturating_sub(before);
    println!(
        "{name:<24} crear {create:>6.0} ms | vista {view:>6.1} | cuatro {four:>6.1} | mover {moving:>6.1} | render: \
         listo {first_render:>6.0}, fotograma más largo {longest:>5.0}, mover {live:>6.1} ms | 200 pasos {:>4} MB | total {:>5} MB",
        mb(history),
        mb(memory_use()),
    );
}

fn many_objects(count: usize) {
    let start = Instant::now();
    let mut scene = Scene::default();
    let mesh = Arc::new(cube(0.7));
    let side = (count as f32).sqrt().ceil() as usize;
    for i in 0..count {
        let object = scene.add("Cubo", mesh.clone(), false);
        object.transform.position = vec3((i % side) as f32, 0.0, (i / side) as f32);
        object.transform.rotation.y = i as f32;
    }
    let mut editor = Editor::new(scene);
    let create = start.elapsed().as_secs_f64() * 1e3;
    report(&mut editor, &format!("{count} objetos"), create);
}

fn big_mesh(n: u32) {
    let start = Instant::now();
    let mut scene = Scene::default();
    scene.add("Toro", Arc::new(torus(1.0, 0.4, n, n / 2)), true);
    let mut editor = Editor::new(scene);
    let create = start.elapsed().as_secs_f64() * 1e3;
    report(&mut editor, &format!("{} M de triángulos", n * n / 1_000_000), create);
}

/// Pesos de los huesos: lo que tarda cada fotograma al pintarlos y lo que ocupa
/// poder deshacerlo.
fn big_weights(n: u32) {
    let mut scene = Scene::default();
    let object = scene.add("Toro", Arc::new(torus(1.0, 0.4, n, n / 2)), true);
    let bone = |parent, x: f32| Bone::new("Hueso", parent, vec3(x, 0.0, 0.0), vec3(x + 1.0, 0.0, 0.0));
    object.set_bones(vec![bone(None, -1.0), bone(Some(0), 0.0)]).expect("huesos");
    let id = object.id;
    let mut editor = Editor::new(scene);
    editor.document.select(Some(id));
    key(&mut editor, 'H');
    let start = Instant::now();
    key(&mut editor, '3');
    draw(&mut editor);
    let open = start.elapsed().as_secs_f64() * 1e3;
    let (y, modifiers) = (500, Modifiers::default());
    let button = Button::Left;
    // Donde haya malla bajo el ratón.
    editor.event(Event::MouseDown { button, x: 640, y, modifiers });
    let mut x = 640;
    let paint = median(|| {
        x += 9;
        mouse(&mut editor, x, y);
        draw(&mut editor);
    });
    editor.event(Event::MouseUp { button, x, y });
    let painted = editor.document.scene.objects[0].is_painted();
    let before = memory_use();
    for i in 0..200 {
        let x = 640 + i % 90;
        editor.event(Event::MouseDown { button, x, y, modifiers });
        mouse(&mut editor, x + 12, y);
        editor.event(Event::MouseUp { button, x: x + 12, y });
    }
    let history = memory_use().saturating_sub(before);
    println!(
        "pesos, {} M de triángulos  abrir {open:>6.0} ms | pintar {paint:>6.1} ms | 200 pinceladas {:>4} MB{}",
        n * n / 1_000_000,
        mb(history),
        if painted { "" } else { " | NO HA PINTADO" },
    );
}

/// Dos toros enlazados: lo que tarda en unirlos, restarlos y dejar lo común.
fn big_solid(n: u32) {
    let ring = torus(1.0, 0.4, n, n / 2);
    let mut place = edilpir_math::Affine::IDENTITY;
    (place.y, place.z, place.t) = (vec3(0.0, 0.0, 1.0), vec3(0.0, -1.0, 0.0), vec3(0.7, 0.03, 0.02));
    let times = [Solid::Join, Solid::Subtract, Solid::Intersect].map(|how| {
        let start = Instant::now();
        let (mesh, open) = ring.combined(&ring, &place, how).expect("sólido");
        assert!(open == 0 && mesh.face_count() > 0, "{how:?}: {open} aristas abiertas");
        format!("{:.0}", start.elapsed().as_secs_f64() * 1e3)
    });
    println!("sólidos  {:>7} caras cada uno | unir, restar, común: {} ms", n * (n / 2), times.join(", "));
}

fn volume(mesh: &Mesh) -> f64 {
    let p = mesh.positions();
    let at = |i: u32| p[i as usize];
    let six = |t: &[u32; 3]| {
        let [a, b, c] = t.map(|i| [at(i).x, at(i).y, at(i).z].map(f64::from));
        a[0] * (b[1] * c[2] - b[2] * c[1]) + a[1] * (b[2] * c[0] - b[0] * c[2]) + a[2] * (b[0] * c[1] - b[1] * c[0])
    };
    mesh.triangles().iter().map(six).sum::<f64>() / 6.0
}

/// Encadena operaciones al azar entre cuerpos, la mitad alineados y a ras. No puede quedar
/// ninguna arista abierta, y los volúmenes tienen que cuadrar: lo que suman los dos es lo
/// que ocupan juntos más lo que comparten.
fn endless_solids(limit: Duration, seed: u64) {
    let start = Instant::now();
    let work = &|thread: u64| {
        let mut r = Random(seed.wrapping_mul(1000).wrapping_add(thread));
        let bodies = [
            cube(1.0), cube(0.5), sphere(0.6, 16, 8), sphere(0.7, 48, 24), cylinder(0.3, 2.0, 12), cylinder(0.5, 1.0, 64),
            torus(0.5, 0.2, 16, 8), torus(0.6, 0.25, 40, 20),
        ];
        let (mut count, mut worst, mut a) = (0u32, 0f64, bodies[0].clone());
        let mut left = 0;
        while start.elapsed() < limit {
            if left == 0 {
                a = bodies[r.next(8) as usize].clone();
                left = 1 + r.next(10);
            }
            left -= 1;
            let b = &bodies[r.next(8) as usize];
            let aligned = r.next(2) == 0;
            let mut some = |steps: u32, size: f32| {
                let n = if aligned { steps } else { 1 << 20 };
                (r.next(n + 1) as f32 / n as f32 - 0.5) * size
            };
            let turn = vec3(some(4, 1.0), some(4, 1.0), some(4, 1.0)) * std::f32::consts::TAU;
            let t = vec3(some(16, 2.0), some(16, 2.0), some(16, 2.0));
            let mut place = edilpir_math::Affine { t, ..edilpir_math::Affine::rotation(turn) };
            if r.next(5) == 0 {
                place.x = -place.x;
            }
            let ways = [Solid::Join, Solid::Subtract, Solid::Intersect];
            let all = ways.map(|how| a.combined(b, &place, how).expect("sólido"));
            let [join, less, common] = all.each_ref().map(|(mesh, _)| volume(mesh));
            let (va, vb) = (volume(&a), volume(b));
            let wrong = (join + common - va - vb).abs().max((less + common - va).abs()) / (va + vb);
            let open = all.each_ref().map(|(_, open)| *open);
            assert!(open == [0; 3] && wrong < 1e-3, "semilla {seed}, hilo {thread}, operación {count}: {open:?} abiertas, error {wrong:e}");
            worst = worst.max(wrong);
            count += 3;
            let [join, less, _] = all;
            let new = if r.next(2) == 0 { join.0 } else { less.0 };
            if new.face_count() == 0 || new.face_count() > 20_000 {
                left = 0;
            } else {
                a = new;
            }
        }
        (count, worst)
    };
    let threads = std::thread::available_parallelism().map_or(1, |n| n.get() as u64 / 2).max(1);
    let done: Vec<(u32, f64)> = std::thread::scope(|s| {
        let all: Vec<_> = (0..threads).map(|t| s.spawn(move || work(t))).collect();
        all.into_iter().map(|t| t.join().expect("sólidos")).collect()
    });
    let (count, worst) = done.iter().fold((0, 0f64), |(n, w), d| (n + d.0, w.max(d.1)));
    println!("sólidos  {count} operaciones encadenadas | ninguna arista abierta, error de volumen máximo {worst:.0e}");
}

/// Guardar y abrir un modelo de otros programas.
fn big_exchange(n: u32) {
    let mut scene = Scene::default();
    scene.add("Toro", Arc::new(torus(1.0, 0.4, n, n / 2)), true);
    let folder = std::env::temp_dir().join(format!("edilpir-cambio-{}", std::process::id()));
    std::fs::create_dir_all(&folder).expect("carpeta");
    let mut line = format!("cambiar  {:>7} caras", n * (n / 2));
    for kind in ["obj", "glb"] {
        let path = folder.join(format!("toro.{kind}"));
        let write = median(|| edilpir_exchange::export(&scene, &path).expect("exportar"));
        let read = median(|| {
            let back = edilpir_exchange::import(&path).expect("importar");
            assert_eq!(back.scene.objects[0].mesh.triangles().len(), scene.objects[0].mesh.triangles().len());
        });
        let size = std::fs::metadata(&path).map_or(0, |m| m.len() as usize);
        line += &format!(" | {kind} ({} MB): guardar {write:.0}, abrir {read:.0} ms", mb(size));
    }
    println!("{line}");
    let _ = std::fs::remove_dir_all(folder);
}

/// Un editor con un toro de `n * n` triángulos, elegido.
fn big_torus(n: u32) -> Editor {
    let mut scene = Scene::default();
    let id = scene.add("Toro", Arc::new(torus(1.0, 0.4, n, n / 2)), true).id;
    let mut editor = Editor::new(scene);
    editor.document.select(Some(id));
    draw(&mut editor);
    editor
}

/// Lo que tarda cada fotograma de una pincelada de lado a lado, sobre la parte de delante.
fn long_stroke(editor: &mut Editor) -> f64 {
    let (mut x, y) = (560, 560);
    editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers: Modifiers::default() });
    let step = median(|| {
        x += 12;
        mouse(editor, x, y);
        draw(editor);
    });
    editor.event(Event::MouseUp { button: Button::Left, x, y });
    step
}

/// Modo edición: lo que tarda cada fotograma al mover y extruir toda la malla.
fn big_edit(n: u32) {
    let mut editor = big_torus(n);
    let start = Instant::now();
    editor.event(Event::Key(Key::Tab, Modifiers::default()));
    draw(&mut editor);
    let enter = start.elapsed().as_secs_f64() * 1e3;
    let view = median(|| draw(&mut editor));
    key(&mut editor, '3');
    key(&mut editor, 'A');
    let mut times = Vec::new();
    for tool in ['G', 'E', 'I'] {
        mouse(&mut editor, 700, 400);
        let start = Instant::now();
        key(&mut editor, tool);
        let begin = start.elapsed().as_secs_f64() * 1e3;
        let mut x = 700;
        let step = median(|| {
            x += 7;
            mouse(&mut editor, x, 400);
            draw(&mut editor);
        });
        times.push(format!("{tool} {begin:.0} + {step:.0}"));
        editor.event(Event::Key(Key::Escape, Modifiers::default()));
    }
    println!(
        "editar {:>7} caras      entrar {enter:>5.0} ms | vista {view:>6.1} | empezar + fotograma: {}",
        n * (n / 2),
        times.join(", ")
    );
}

/// Escultura: lo que tarda cada fotograma de una pincelada que no para.
fn big_sculpt(n: u32) {
    let mut editor = big_torus(n);
    let start = Instant::now();
    key(&mut editor, 'E');
    let enter = start.elapsed().as_secs_f64() * 1e3;
    let mut times = Vec::new();
    for (brush, name) in [('1', "inflar"), ('2', "suavizar"), ('3', "arrastrar")] {
        key(&mut editor, brush);
        let before = editor.document.scene.objects[0].mesh.clone();
        let step = long_stroke(&mut editor);
        assert!(!Arc::ptr_eq(&before, &editor.document.scene.objects[0].mesh), "{name} no ha tocado la malla");
        times.push(format!("{name} {step:.1}"));
    }
    // Con detalle dinámico, cambiando además los triángulos.
    key(&mut editor, 'D');
    key(&mut editor, '1');
    let before = editor.document.scene.objects[0].mesh.triangles().len();
    let step = long_stroke(&mut editor);
    let more = editor.document.scene.objects[0].mesh.triangles().len() as i64 - before as i64;
    times.push(format!("dinámico {step:.1} ({more:+} triángulos)"));
    println!("esculpir {:>7} triángulos entrar {enter:>5.0} ms | fotograma: {} ms", n * n, times.join(", "));
}

/// Lo que tarda en repartirse una malla entre veinte huesos y cada fotograma de una
/// postura.
fn big_pose(n: u32) {
    let mut scene = Scene::default();
    let o = scene.add("Toro", Arc::new(torus(1.0, 0.4, n, n / 2)), true);
    let at = |i: usize| {
        let (sin, cos) = (i as f32 * std::f32::consts::TAU / 21.0).sin_cos();
        vec3(cos, 0.0, sin)
    };
    let bone = |i: usize| Bone::new(&format!("Hueso {i}"), i.checked_sub(1), at(i), at(i + 1));
    o.set_bones((0..20).map(bone).collect()).expect("huesos");
    let start = Instant::now();
    o.weights();
    let bind = start.elapsed().as_secs_f64() * 1e3;
    let id = o.id;
    let mut editor = Editor::new(scene);
    draw(&mut editor);
    let mut turn = 0.0;
    let mut pose = |editor: &mut Editor| {
        turn += 0.01;
        let object = editor.document.scene.get_mut(id).expect("toro");
        object.turn_bones(&[vec3(0.0, turn, turn); 20], 0);
    };
    let bend = median(|| pose(&mut editor));
    let frame = median(|| {
        pose(&mut editor);
        draw(&mut editor);
    });
    println!("posar    {:>7} triángulos repartir {bind:>4.0} ms | deformar {bend:.1} | fotograma {frame:.1} ms", n * n);
}

struct Random(u64);

impl Random {
    fn next(&mut self, below: u32) -> u32 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        ((self.0 >> 33) % below as u64) as u32
    }
}

/// La de ejemplo, con una imagen en el cubo.
fn chaos_scene() -> Scene {
    let mut scene = demo_scene();
    let raw = [0, 255, 0, 0, 0, 255, 0, 0, 0, 0, 255, 255, 255, 255];
    let png = stored_png(2, 2, &raw);
    montage(&mut scene, &png);
    let image = Texture::new("Imagen", png).expect("imagen");
    let block = Shared::make_mut(&mut scene.objects[3]);
    (block.material.pattern, block.texture) = (Pattern::Image, Some(Arc::new(image)));
    scene.add_sound(beep(0)).expect("sonido");
    scene.add_sound(beep(9)).expect("sonido");
    scene
}

/// Pone huesos al azar a un objeto, o tira de los que tiene.
fn bones(editor: &mut Editor, r: &mut Random, size: (u32, u32)) {
    let count = editor.document.scene.objects.len();
    if count == 0 {
        return;
    }
    for _ in 0..3 {
        editor.event(Event::Key(Key::Escape, Modifiers::default()));
    }
    let id = editor.document.scene.objects[r.next(count as u32) as usize].id;
    editor.document.select(Some(id));
    key(editor, 'F');
    // La cámara tarda un poco en llegar.
    std::thread::sleep(Duration::from_millis(200));
    editor.draw(size.0 as usize, size.1 as usize, 1.0);
    key(editor, 'H');
    let middle = editor.view_center();
    let near = |r: &mut Random, middle: i32| middle + r.next(200) as i32 - 100;
    for task in ['1', '2', '3'] {
        key(editor, task);
        for _ in 0..r.next(8) {
            let (x, y) = (near(r, middle.0), near(r, middle.1));
            let modifiers = Modifiers { ctrl: r.next(4) == 0, shift: r.next(4) == 0 };
            editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
            if r.next(2) == 0 {
                editor.event(Event::MouseMove { x: near(r, middle.0), y: near(r, middle.1), modifiers });
                editor.draw(size.0 as usize, size.1 as usize, 1.0);
            }
            editor.event(Event::MouseUp { button: Button::Left, x, y });
        }
        if r.next(3) == 0 {
            key(editor, 'I');
        }
    }
}

/// Le da física a un objeto al azar desde el panel, la pone en marcha y sigue.
fn physics(editor: &mut Editor, r: &mut Random, size: (u32, u32)) {
    let count = editor.document.scene.objects.len();
    if count == 0 || size.0 < 400 {
        return;
    }
    editor.event(Event::Key(Key::Escape, Modifiers::default()));
    let id = editor.document.scene.objects[r.next(count as u32) as usize].id;
    editor.document.select(Some(id));
    control(editor, size, "Física", 0, (0, 0));
    control(editor, size, ["Tela", "Rígido", "Fijo", "Líquido"][r.next(4) as usize], 0, (0, 0));
    editor.event(Event::Key(Key::Space, Modifiers::default()));
    for _ in 0..r.next(12) {
        editor.draw(size.0 as usize, size.1 as usize, 1.0);
    }
    // A veces sus ajustes, o quedarse con el resultado.
    for _ in 0..r.next(3) {
        any_control(editor, r, size);
    }
}

/// Le pone pelo a un objeto al azar y le cambia unos cuantos ajustes.
fn hair(editor: &mut Editor, r: &mut Random, size: (u32, u32)) {
    let count = editor.document.scene.objects.len();
    if count == 0 || size.0 < 400 {
        return;
    }
    editor.event(Event::Key(Key::Escape, Modifiers::default()));
    let id = editor.document.scene.objects[r.next(count as u32) as usize].id;
    editor.document.select(Some(id));
    control(editor, size, "Pelo", 0, (0, 0));
    control(editor, size, "Poner pelo", 0, (0, 0));
    const NAMES: [&str; 15] = [
        "Vaivén", "Pelos", "Tramos", "Largo", "Grosor (mm)", "Desorden", "Peso", "Mechones", "Rizo", "Vueltas", "Variar",
        "Selección", "En todo", "R2", "Quitar el pelo",
    ];
    for _ in 0..r.next(6) {
        let by = (r.next(300) as i32 - 150, 0);
        control(editor, size, NAMES[r.next(15) as usize], 0, by);
    }
}

/// Peina un objeto al azar con unos cuantos trazos.
fn comb(editor: &mut Editor, r: &mut Random, size: (u32, u32)) {
    let count = editor.document.scene.objects.len() as u32;
    if count == 0 || size.0 < 400 {
        return;
    }
    for _ in 0..3 {
        editor.event(Event::Key(Key::Escape, Modifiers::default()));
    }
    let id = editor.document.scene.objects[r.next(count) as usize].id;
    editor.document.select(Some(id));
    key(editor, 'F');
    // La cámara tarda un poco en llegar.
    std::thread::sleep(Duration::from_millis(200));
    editor.draw(size.0 as usize, size.1 as usize, 1.0);
    key(editor, 'P');
    let middle = editor.view_center();
    for _ in 0..r.next(8) {
        let place = |r: &mut Random| (middle.0 + r.next(200) as i32 - 100, middle.1 + r.next(200) as i32 - 100);
        let ((x, y), to) = (place(r), place(r));
        let modifiers = Modifiers { ctrl: r.next(4) == 0, shift: r.next(4) == 0 };
        editor.event(Event::Key(Key::Char((b'1' + r.next(5) as u8) as char), Modifiers::default()));
        editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
        editor.draw(size.0 as usize, size.1 as usize, 1.0);
        editor.event(Event::MouseMove { x: to.0, y: to.1, modifiers });
        editor.draw(size.0 as usize, size.1 as usize, 1.0);
        editor.event(match r.next(5) {
            0 => Event::Key(Key::Escape, modifiers),
            _ => Event::MouseUp { button: Button::Left, x: to.0, y: to.1 },
        });
    }
    if r.next(2) == 0 {
        editor.event(Event::Key(Key::Char('P'), Modifiers::default()));
    }
}

/// Juega un rato con lo que haya, o con el juego de muestra, tocándolo todo.
fn play(editor: &mut Editor, r: &mut Random, size: (u32, u32)) {
    editor.event(Event::Key(Key::Escape, Modifiers::default()));
    editor.event(Event::Key(Key::Escape, Modifiers::default()));
    if r.next(3) == 0 {
        editor.begin(6);
    }
    editor.event(Event::Key(Key::F5, Modifiers::default()));
    let keys = [Key::Char('W'), Key::Char('A'), Key::Char('S'), Key::Char('D'), Key::Space, Key::Shift, Key::Up, Key::Left, Key::Char('R')];
    for _ in 0..r.next(60) {
        let which = keys[r.next(keys.len() as u32) as usize];
        editor.event(match r.next(12) {
            0..=4 => Event::Key(which, Modifiers::default()),
            5..=6 => Event::KeyUp(which),
            7..=9 => Event::Turn { dx: r.next(400) as i32 - 200, dy: r.next(200) as i32 - 100 },
            10 => Event::Wheel(r.next(9) as f32 - 4.0, Modifiers::default()),
            _ if r.next(2) == 0 => Event::Blur,
            _ => Event::MouseDown { button: Button::Left, x: 300, y: 200, modifiers: Modifiers::default() },
        });
        editor.draw(size.0 as usize, size.1 as usize, 1.0);
    }
    editor.event(Event::Key(Key::Escape, Modifiers::default()));
}

/// Hace que un objeto al azar eche partículas y le cambia unos cuantos ajustes.
fn swarm(editor: &mut Editor, r: &mut Random, size: (u32, u32)) {
    let count = editor.document.scene.objects.len() as u32;
    if count == 0 || size.0 < 400 {
        return;
    }
    for _ in 0..3 {
        editor.event(Event::Key(Key::Escape, Modifiers::default()));
    }
    let [a, b] = [0; 2].map(|_| editor.document.scene.objects[r.next(count) as usize].id);
    editor.document.select_all([a, b]);
    // A veces chocan con otro, y a veces hace viento.
    if r.next(2) == 0 {
        let other = editor.document.scene.objects[r.next(count) as usize].id;
        editor.document.scene.get_mut(other).unwrap().physics.kind = PhysicsKind::Wall;
        editor.document.scene.world.wind = r.next(12) as f32;
    }
    control(editor, size, "Partículas", 0, (0, 0));
    control(editor, size, "Echar partículas", 0, (0, 0));
    const NAMES: [&str; 24] = [
        "Fuego", "Humo", "Chispas", "Lluvia", "Nieve", "Confeti", "Cuántas", "Vida (s)", "Desde", "Hasta", "Rapidez", "Abrirse",
        "Variar", "Peso", "Aire", "Remolino", "Rebote", "Chocan con el suelo", "Bola", "Objeto", "Tamaño", "Mengua",
        "Esconder el objeto", "Quitar las partículas",
    ];
    for _ in 0..r.next(6) {
        let by = (r.next(300) as i32 - 150, 0);
        control(editor, size, NAMES[r.next(24) as usize], 0, by);
    }
}

/// Repite un objeto al azar, o añade un texto, y le cambia unos cuantos ajustes.
fn clones(editor: &mut Editor, r: &mut Random, size: (u32, u32)) {
    let count = editor.document.scene.objects.len() as u32;
    if count == 0 || size.0 < 400 {
        return;
    }
    for _ in 0..3 {
        editor.event(Event::Key(Key::Escape, Modifiers::default()));
    }
    if r.next(3) == 0 {
        editor.event(Event::Key(Key::F3, Modifiers::default()));
        "texto".chars().for_each(|c| drop(editor.event(Event::Text(c))));
        editor.event(Event::Key(Key::Enter, Modifiers::default()));
        editor.draw(size.0 as usize, size.1 as usize, 1.0);
        (0..r.next(5)).for_each(|_| drop(editor.event(Event::Text(char::from(b' ' + r.next(95) as u8)))));
        editor.event(Event::Key(Key::Enter, Modifiers::default()));
        for _ in 0..r.next(4) {
            let name = ["Letra", "Grosor", "Separar", "Bisel", "Finura de las curvas"][r.next(5) as usize];
            control(editor, size, name, 0, (r.next(200) as i32 - 100, 0));
        }
    } else {
        let [a, b] = [0; 2].map(|_| editor.document.scene.objects[r.next(count) as usize].id);
        editor.document.select_all([a, b]);
    }
    control(editor, size, "Clones", 0, (0, 0));
    control(editor, size, "Repetir", 0, (0, 0));
    const NAMES: [&str; 32] = [
        "Muro", "Ola", "Hélice", "Nube", "Torre", "Corro", "Reja", "Corona", "Espiral", "Encima", "X", "Y", "Z", "Radio", "Alto",
        "Copias", "Vueltas", "Otro azar", "Tamaño de la última", "Girar", "Encoger", "Subir", "Crecer", "Largo", "Desde", "Hasta",
        "Usar otro objeto", "Alcance", "Apartar", "Azar", "Convertir en objetos", "No repetir",
    ];
    for _ in 0..r.next(8) {
        let by = (r.next(120) as i32 - 60, 0);
        control(editor, size, NAMES[r.next(32) as usize], 0, by);
    }
}

/// Añade una forma cualquiera y le cambia la malla: la reduce, la rehace o le tiende puentes.
fn rebuild(editor: &mut Editor, r: &mut Random, size: (u32, u32)) {
    if size.0 < 400 || editor.document.scene.objects.len() > 60 {
        return;
    }
    for _ in 0..3 {
        editor.event(Event::Key(Key::Escape, Modifiers::default()));
    }
    const SHAPES: [&str; 8] = ["capsula", "tubo hueco", "muelle", "engranaje", "escalera", "terreno", "cubo", "toro"];
    editor.event(Event::Key(Key::F3, Modifiers::default()));
    SHAPES[r.next(8) as usize].chars().for_each(|c| drop(editor.event(Event::Text(c))));
    editor.event(Event::Key(Key::Enter, Modifiers::default()));
    // Alta, para que se vea la página entera.
    let tall = (size.0.max(700), 2200);
    control(editor, tall, "Modificadores", 0, (0, 0));
    for _ in 0..r.next(4) {
        control(editor, tall, ["Dejar %", "Cuadros"][r.next(2) as usize], 0, (r.next(160) as i32 - 120, 0));
        control(editor, tall, ["Reducir", "Malla nueva"][r.next(2) as usize], 0, (0, 0));
    }
    // Dos caras al azar, o unas aristas, y un puente entre ellas.
    editor.event(Event::Key(Key::Tab, Modifiers::default()));
    key(editor, ['2', '3', '3'][r.next(3) as usize]);
    for _ in 0..1 + r.next(4) {
        let (x, y) = (r.next(size.0) as i32, r.next(size.1) as i32);
        let modifiers = Modifiers { ctrl: false, shift: true };
        editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
        editor.event(Event::MouseUp { button: Button::Left, x, y });
    }
    key(editor, 'J');
    editor.draw(size.0 as usize, size.1 as usize, 1.0);
    elements(editor, r, size);
}

/// Elige por bucles, mueve con influencia, relaja, gira y separa; al salir, deja caer y ciñe.
fn elements(editor: &mut Editor, r: &mut Random, size: (u32, u32)) {
    for _ in 0..r.next(14) {
        let (x, y) = (r.next(size.0) as i32, r.next(size.1) as i32);
        let modifiers = Modifiers { ctrl: r.next(2) == 0, shift: r.next(3) == 0 };
        match r.next(8) {
            0..=1 => for _ in 0..2 {
                editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
                editor.event(Event::MouseUp { button: Button::Left, x, y });
            },
            2..=3 => {
                let letter = ['+', '-', 'L', 'I'][r.next(4) as usize];
                editor.event(Event::Key(Key::Char(letter), Modifiers { ctrl: true, shift: false }));
            }
            4 => {
                key(editor, ['O', 'O', '1', '2', '3'][r.next(5) as usize]);
                key(editor, ['G', 'R', 'S'][r.next(3) as usize]);
                for _ in 0..r.next(4) {
                    editor.event(Event::MouseMove { x: r.next(size.0) as i32, y: r.next(size.1) as i32, modifiers });
                    editor.event(Event::Wheel(r.next(21) as f32 - 10.0, Modifiers::default()));
                }
                editor.event(Event::Key([Key::Enter, Key::Escape][r.next(2) as usize], Modifiers::default()));
            }
            5 => key(editor, 'T'),
            6 => {
                let word = ["dar la vuelta", "caras hacia", "anillo", "bucle"][r.next(4) as usize];
                editor.event(Event::Key(Key::F3, Modifiers::default()));
                word.chars().for_each(|c| drop(editor.event(Event::Text(c))));
                editor.event(Event::Key(Key::Enter, Modifiers::default()));
            }
            _ => key(editor, 'P'),
        }
        if r.next(3) == 0 {
            editor.draw(size.0 as usize, size.1 as usize, 1.0);
        }
    }
    for _ in 0..3 {
        editor.event(Event::Key(Key::Escape, Modifiers::default()));
    }
    editor.event(Event::Key(Key::Tab, Modifiers::default()));
    if r.next(2) == 0 {
        key(editor, 'A');
    }
    if r.next(3) == 0 {
        editor.event(Event::Key(Key::F3, Modifiers::default()));
        "cenir".chars().for_each(|c| drop(editor.event(Event::Text(c))));
        editor.event(Event::Key(Key::Enter, Modifiers::default()));
    }
    editor.event(Event::Key(Key::End, Modifiers::default()));
    editor.draw(size.0 as usize, size.1 as usize, 1.0);
}

/// Pone un script de ejemplo en un objeto y lo edita sin ton ni son. Al acabar lo quita: lo
/// que sale no se compila.
fn code(editor: &mut Editor, r: &mut Random, size: (u32, u32)) -> bool {
    let count = editor.document.scene.objects.len() as u32;
    if count == 0 {
        return false;
    }
    let id = editor.document.scene.objects[r.next(count) as usize].id;
    for _ in 0..3 {
        editor.event(Event::Key(Key::Escape, Modifiers::default()));
    }
    editor.document.select_all([id]);
    editor.write_script(r.next(5) * 4 + r.next(4));
    let keys = [Key::Up, Key::Down, Key::Left, Key::Right, Key::Home, Key::End, Key::PageUp, Key::PageDown, Key::Enter, Key::Tab, Key::Backspace, Key::Delete];
    for _ in 0..20 + r.next(200) {
        let modifiers = Modifiers { ctrl: r.next(5) == 0, shift: r.next(3) == 0 };
        let event = match r.next(8) {
            0..=2 => Event::Key(keys[r.next(keys.len() as u32) as usize], modifiers),
            3..=4 => Event::Text(char::from_u32(r.next(300)).unwrap_or('{')),
            5 => Event::Key(Key::Char(b"ACVXZY"[r.next(6) as usize] as char), Modifiers { ctrl: true, shift: false }),
            6 => Event::MouseMove { x: r.next(size.0) as i32, y: r.next(size.1) as i32, modifiers },
            _ => {
                let (x, y) = (r.next(size.0) as i32, size.1 as i32 * 2 / 3);
                editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers: Modifiers::default() });
                Event::MouseUp { button: Button::Left, x, y }
            }
        };
        editor.event(event);
        if r.next(4) == 0 {
            editor.draw(size.0 as usize, size.1 as usize, 1.0);
        }
    }
    editor.commit_code();
    let had = editor.document.scene.get(id).is_some_and(|o| o.script().is_some());
    for o in &mut editor.document.scene.objects {
        if o.script().is_some() {
            Shared::make_mut(o).set_script(None);
        }
    }
    had
}

/// Hace que un objeto al azar corte a otro sin aplicarlo, y a veces lo mueve encima de él.
fn cut(editor: &mut Editor, r: &mut Random) {
    let count = editor.document.scene.objects.len() as u32;
    if count < 2 {
        return;
    }
    for _ in 0..3 {
        editor.event(Event::Key(Key::Escape, Modifiers::default()));
    }
    let [a, b] = [0; 2].map(|_| &editor.document.scene.objects[r.next(count) as usize]);
    let (a, b, place) = (a.id, b.id, b.transform.position);
    editor.document.select_all([a, b]);
    editor.event(Event::Key(Key::Char('-'), Modifiers { ctrl: false, shift: true }));
    if r.next(2) == 0
        && let Some(object) = editor.document.scene.get_mut(a)
        && object.motion.is_empty()
    {
        object.transform.position = place;
    }
}

/// Usa un control por su nombre: un clic, o un arrastre de `by`. Falso si no se ve.
fn control(editor: &mut Editor, size: (u32, u32), name: &str, nth: usize, by: (i32, i32)) -> bool {
    let draw = |editor: &mut Editor| drop(editor.draw(size.0 as usize, size.1 as usize, 1.0));
    edilpir_ui::watch();
    draw(editor);
    let Some(at) = edilpir_ui::spot(name, nth) else { return false };
    let (x, y) = (at.x + at.w / 2, at.y + at.h / 2);
    let modifiers = Modifiers::default();
    editor.event(Event::MouseMove { x, y, modifiers });
    editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
    draw(editor);
    if by != (0, 0) {
        editor.event(Event::MouseMove { x: x + by.0, y: y + by.1, modifiers });
        draw(editor);
    }
    editor.event(Event::MouseUp { button: Button::Left, x: x + by.0, y: y + by.1 });
    draw(editor);
    true
}

/// Material de un objeto al azar, o la composición: añade nodos, los conecta como caiga y los cambia.
fn materials(editor: &mut Editor, r: &mut Random, size: (u32, u32)) -> bool {
    let count = editor.document.scene.objects.len() as u32;
    if count == 0 {
        return false;
    }
    let id = editor.document.scene.objects[r.next(count) as usize].id;
    editor.document.select(Some(id));
    edilpir_ui::watch();
    editor.draw(size.0 as usize, size.1 as usize, 1.0);
    if edilpir_ui::spot("Quitar todos los nodos", 0).is_none() {
        control(editor, size, "Nodos del material", 0, (0, 0));
    }
    match r.next(3) {
        0 => return composition(editor, r, size),
        1 => return behavior(editor, r, size),
        _ => {}
    }
    control(editor, size, "Del material", 0, (0, 0));
    const NAMES: [&str; 18] = [
        "Dibujo", "Color", "Colocar", "Ruido", "Celdas", "Ondas", "Cuadros", "Ladrillos", "Degradado", "Mezclar",
        "Cuenta", "Bordes", "Madera", "Mármol", "Óxido", "Piedra", "Quitar nodo", "Quitar todos los nodos",
    ];
    let mut used = false;
    for _ in 0..2 + r.next(10) {
        used |= control(editor, size, NAMES[r.next(18) as usize], 0, (0, 0));
        // De una salida cualquiera a otro sitio, que a veces es una entrada.
        let kind = ["Ruido", "Degradado", "Mezclar", "Celdas", "Cuenta", "Colocar"][r.next(6) as usize];
        let input = ["Lugar", "Valor", "Uno", "Otro", "Escala", "Color", "Relieve", "Vidrio", "Metal"][r.next(9) as usize];
        let spots = [format!("Sale {kind}"), format!("Entra {input}")].map(|name| edilpir_ui::spot(&name, r.next(3) as usize));
        if let [Some(a), Some(b)] = spots {
            control(editor, size, &format!("Sale {kind}"), 0, (b.x - a.x, b.y - a.y));
        }
    }
    used
}

/// Lo que hace al jugar, al azar. Se queda en el objeto para cuando se juegue.
fn behavior(editor: &mut Editor, r: &mut Random, size: (u32, u32)) -> bool {
    let tab = (0..3).find(|&n| {
        control(editor, size, "Al jugar", n, (0, 0));
        edilpir_ui::spot("Interrup.", 0).is_some()
    });
    if tab.is_none() {
        return false;
    }
    const NAMES: [&str; 35] = [
        "Empezar", "Tecla", "Tocarlo", "Cerca", "Cada rato", "Esperar", "Interrup.", "Juntar", "Comparar", "Dato", "Azar", "Contar", "Cuenta", "Despacio", "Mover", "Girar", "Colocar",
        "Perseguir", "Tamaño", "Color", "Ocultar", "Empujar", "Copiar", "Puntos", "Mensaje", "Sonido", "Partida", "Moneda", "Puerta", "Enemigo", "Ascensor", "Lámpara", "Disparar",
        "Quitar nodo", "Quitar todos los nodos",
    ];
    const ENTRIES: [&str; 10] = ["Cuándo", "Una", "Otra", "Uno", "Otro", "X", "Y", "Veces", "Hasta", "Metros"];
    let mut used = false;
    for _ in 0..3 + r.next(12) {
        used |= control(editor, size, NAMES[r.next(35) as usize], 0, (0, 0));
        let kind = ["Tecla", "Dato", "Cuenta", "Cada cierto tiempo", "Interruptor", "Mover"][r.next(6) as usize];
        let spots = [format!("Sale {kind}"), format!("Entra {}", ENTRIES[r.next(10) as usize])];
        if let [Some(a), Some(b)] = spots.map(|name| edilpir_ui::spot(&name, r.next(3) as usize)) {
            control(editor, size, &format!("Sale {kind}"), 0, (b.x - a.x, b.y - a.y));
        }
    }
    used
}

/// La composición al azar, como `materials`.
fn composition(editor: &mut Editor, r: &mut Random, size: (u32, u32)) -> bool {
    control(editor, size, "De la imagen", 0, (0, 0));
    const NAMES: [&str; 37] = [
        "Montaje", "Un objeto", "Máscara", "Clave del nodo", "Clave anterior", "Clave siguiente", "Elegir...", "Usar el elegido", "Escena", "Distancia", "Color", "Forma", "Tono", "Luces", "Degradado", "Mezclar", "Cuenta", "Buscar", "Planos", "Grano",
        "Desenfocar", "Resplandor", "Contornos", "Mosaico", "Lente", "Mover", "Cine", "Sueño", "Niebla", "Cómic", "Noche",
        "Antigua", "Estrellas", "Píxeles", "Maqueta", "Quitar nodo", "Quitar todos los nodos",
    ];
    const ENTRIES: [&str; 7] = ["Imagen", "Uno", "Otro", "Cuánto", "Valor", "Primero", "Color"];
    let mut used = false;
    for _ in 0..2 + r.next(10) {
        if r.next(6) == 0 {
            editor.document.set_frame(r.next(40) as f32);
        }
        used |= control(editor, size, NAMES[r.next(37) as usize], r.next(3) as usize / 2, (0, 0));
        let kind = ["Forma", "Distancia", "Tono", "Contornos", "Desenfocar", "Mezclar"][r.next(6) as usize];
        let spots = [format!("Sale {kind}"), format!("Entra {}", ENTRIES[r.next(7) as usize])];
        if let [Some(a), Some(b)] = spots.map(|name| edilpir_ui::spot(&name, r.next(3) as usize)) {
            control(editor, size, &format!("Sale {kind}"), 0, (b.x - a.x, b.y - a.y));
        }
    }
    used
}

/// Una curva al azar: sus puntos, su clase, algo que la recorre y copias a lo largo.
fn curves(editor: &mut Editor, r: &mut Random, size: (u32, u32)) -> bool {
    let size = (size.0.max(700), size.1.max(1400));
    let first = editor.document.scene.objects.first().map(|o| o.id);
    editor.document.select(None);
    control(editor, size, ["Tubo", "Cinta", "Torno", "Perfil con grosor"][r.next(4) as usize], 0, (0, 0));
    let Some(id) = editor.document.selection().filter(|&id| editor.document.scene.get(id).is_some_and(|o| o.curve().is_some())) else {
        return false;
    };
    const NAMES: [&str; 14] = [
        "Tubo", "Cinta", "Torno", "Perfil", "Cerrada", "Añadir", "Quitar", "Hace esquina", "Todo suave", "Todo esquinas",
        "Radio", "Tramos entre puntos", "Ancho aquí", "Vueltas sobre sí misma",
    ];
    for _ in 0..3 + r.next(12) {
        let by = (r.next(200) as i32 - 100, 0);
        control(editor, size, NAMES[r.next(14) as usize], r.next(2) as usize, by);
        // Un punto cualquiera, con el ratón.
        let place = editor.document.scene.get(id).and_then(|o| {
            let (_, knots) = o.curve()?;
            Some(o.transform.matrix().point(Vec3::from_array(knots[r.next(knots.len() as u32) as usize].at)))
        });
        if let Some((x, y)) = place.and_then(|p| editor.spot_of(p)) {
            let modifiers = Modifiers::default();
            editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
            let to = (x + r.next(300) as i32 - 150, y + r.next(200) as i32 - 100);
            editor.event(Event::MouseMove { x: to.0, y: to.1, modifiers: Modifiers { shift: r.next(3) == 0, ctrl: false } });
            editor.draw(size.0 as usize, size.1 as usize, 1.0);
            editor.event(Event::MouseUp { button: Button::Left, x: to.0, y: to.1 });
        }
    }
    if r.next(3) == 0 {
        control(editor, size, "Llevar la cámara", 0, (0, 0));
    }
    if let Some(first) = first.filter(|&f| f != id && r.next(2) == 0) {
        editor.document.select(Some(first));
        editor.document.toggle(id);
        control(editor, size, "Llevar lo elegido", 0, (0, 0));
        editor.document.select(Some(id));
        editor.document.toggle(first);
        control(editor, size, "Clones", 0, (0, 0));
        control(editor, size, "Repetir", 0, (0, 0));
        control(editor, size, "Por una curva", 0, (0, 0));
        control(editor, size, "Avanzan (m/s)", 0, (r.next(100) as i32 - 50, 0));
    }
    true
}

/// Rompe un objeto y anima un material y la luz.
fn breaking(editor: &mut Editor, r: &mut Random, size: (u32, u32)) -> bool {
    let count = editor.document.scene.objects.len() as u32;
    if count == 0 {
        return false;
    }
    // Alta, para que se vea la página entera.
    let size = (size.0.max(700), 2200);
    editor.document.select(Some(editor.document.scene.objects[r.next(count) as usize].id));
    control(editor, size, "Del material", 0, (0, 0));
    for name in ["Clave del material", "Emisión", "Metal", "Quitar todas"] {
        if r.next(3) > 0 {
            control(editor, size, name, 0, (r.next(100) as i32, 0));
        }
    }
    control(editor, size, "Mundo y cámara", 0, (0, 0));
    for name in ["Clave de luz y cámara", "Altura del sol", "Exposición", "Desenfoque", "Quitar todas"] {
        if r.next(3) > 0 {
            control(editor, size, name, 0, (r.next(100) as i32, 0));
        }
    }
    control(editor, size, "Física", 0, (0, 0));
    control(editor, size, ["Trozos", "Golpe", "Astillas", "Ladrillos"][r.next(4) as usize], 0, (0, 0));
    control(editor, size, "Romper", 0, (0, 0));
    editor.document.selected().len() > 1
}

/// Uno cualquiera de los que se ven.
fn any_control(editor: &mut Editor, r: &mut Random, size: (u32, u32)) -> bool {
    let by = if r.next(3) == 0 { (r.next(200) as i32 - 100, r.next(60) as i32 - 30) } else { (0, 0) };
    control(editor, size, "", r.next(70) as usize, by)
}

/// Una imagen, un título y un color, unos encima de otros.
fn montage(scene: &mut Scene, png: &[u8]) {
    let mut picture = Piece::picture("Foto", png, 2, 40).expect("imagen");
    (picture.size, picture.at, picture.key) = (0.4, [0.3, 0.7], 0.2);
    let mut card = Piece::card([0.2, 0.1, 0.4], 0, 20);
    (card.rise, card.fall, card.blend) = (0.2, 0.3, 1);
    let mut title = Piece::title("Edilpir ñ", 5, 30);
    title.keys.set(5, [0.0, 0.2, 0.5, 0.1, 0.0, 1.0, 1.0, 1.0]);
    title.keys.set(25, [1.0, 0.8, 0.5, 0.3, 0.0, 1.0, 0.5, 0.0]);
    title.keys.set_slope(5, 1, Side::Out, Some(0.1));
    for piece in [picture, title, card] {
        scene.add_clip(piece).expect("montaje");
    }
}

/// Dos segundos de un tono.
fn beep(start: u32) -> Sound {
    let samples = (0..16_000).map(|i| ((i as f32 * 0.3).sin() * 9000.0) as i16).collect();
    Sound::new("Tono", &Clip { samples, channels: 1, rate: 8000 }, start).expect("sonido")
}

/// Uso aleatorio sin pausa. La interfaz nunca debe fallar, la escena debe seguir
/// siendo válida y deshacerlo todo debe devolver el estado inicial del historial.
fn chaos(limit: Duration, seed: u64) {
    let mut r = Random(seed);
    let mut editor = Editor::new(chaos_scene());
    let (start, mut events, mut frames, mut peak) = (Instant::now(), 0u64, 0u64, 0);
    // Triángulos a la vista en el pico, con el pelo y las copias.
    let mut most = 0;
    let (mut size, mut boned, mut moved, mut used, mut cuts, mut shaded, mut haired, mut flying, mut combed, mut copied, mut written, mut curved, mut broken, mut played, mut coded) = ((900, 600), 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64, 0u64);
    while start.elapsed() < limit {
        for _ in 0..1 + r.next(6) {
            let (x, y) = (r.next(size.0 + 40) as i32 - 20, r.next(size.1 + 40) as i32 - 20);
            let modifiers = Modifiers { ctrl: r.next(6) == 0, shift: r.next(4) == 0 };
            let button = [Button::Left, Button::Left, Button::Middle, Button::Right][r.next(4) as usize];
            let keys = b"GRSXYZGRSXYZVFDNOSZY123AEIBKFMEIB123CACLTLTLTIIIEE12345E0123456789.-H12HXR3H3QQ+-+-P";
            let event = match r.next(13) {
                0 if r.next(4) == 0 => {
                    let keys = [Key::F2, Key::F3, Key::Up, Key::Down, Key::Left, Key::Right, Key::Pad('1'), Key::Pad('7'), Key::Pad('5'), Key::Pad('.')];
                    Event::Key(keys[r.next(keys.len() as u32) as usize], modifiers)
                }
                12 => Event::Text(char::from_u32(r.next(300)).unwrap_or(' ')),
                0..=3 => Event::MouseMove { x, y, modifiers },
                4..=5 => Event::MouseDown { button, x, y, modifiers },
                6..=7 => Event::MouseUp { button, x, y },
                8 => Event::Wheel(r.next(9) as f32 - 4.0, modifiers),
                9 => Event::Key(
                    [Key::Escape, Key::Enter, Key::Delete, Key::Home, Key::Tab, Key::Tab, Key::Backspace, Key::Space]
                        [r.next(8) as usize],
                    modifiers,
                ),
                _ => {
                    let c = keys[r.next(keys.len() as u32) as usize] as char;
                    Event::Key(Key::Char(c), modifiers)
                }
            };
            editor.event(event);
            events += 1;
            // Para llegar a cualquier parte de la línea de tiempo.
            if r.next(30) == 0 {
                // Con las curvas abiertas es más alta.
                let tall = [130, 370][r.next(2) as usize];
                let (x, y) = (42 + r.next(700) as i32, size.1 as i32 - 24 - r.next(tall) as i32);
                let modifiers = Modifiers::default();
                editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
                editor.draw(size.0 as usize, size.1 as usize, 1.0);
                editor.event(Event::MouseMove { x: x + r.next(200) as i32 - 100, y, modifiers });
                editor.draw(size.0 as usize, size.1 as usize, 1.0);
                editor.event(Event::MouseUp { button: Button::Left, x, y });
            }
            // Un esqueleto necesita varios clics seguidos sobre el mismo objeto.
            if r.next(120) == 0 {
                bones(&mut editor, &mut r, size);
            }
            if r.next(120) == 0 {
                physics(&mut editor, &mut r, size);
            }
            if r.next(120) == 0 {
                play(&mut editor, &mut r, size);
                played += 1;
            }
            if r.next(120) == 0 {
                cut(&mut editor, &mut r);
            }
            if r.next(150) == 0 {
                coded += code(&mut editor, &mut r, size) as u64;
            }
            if r.next(150) == 0 {
                hair(&mut editor, &mut r, size);
            }
            if r.next(120) == 0 {
                comb(&mut editor, &mut r, size);
            }
            if r.next(150) == 0 {
                swarm(&mut editor, &mut r, size);
            }
            if r.next(120) == 0 {
                clones(&mut editor, &mut r, size);
            }
            if r.next(120) == 0 {
                shaded += materials(&mut editor, &mut r, size) as u64;
            }
            if r.next(150) == 0 {
                curved += curves(&mut editor, &mut r, size) as u64;
            }
            if r.next(120) == 0 {
                broken += breaking(&mut editor, &mut r, size) as u64;
            }
            if r.next(100) == 0 {
                rebuild(&mut editor, &mut r, size);
            }
            // El panel ocupa poco: así también se prueban sus páginas.
            if r.next(25) == 0 {
                used += any_control(&mut editor, &mut r, size) as u64;
            }
        }
        if r.next(60) == 0 {
            size = (1 + r.next(1000), 1 + r.next(700));
        }
        let (w, h) = (size.0 as usize, size.1 as usize);
        assert_eq!(editor.draw(w, h, 1.0).0.len(), w * h);
        frames += 1;
        let seen = editor.display();
        let own = editor.document.scene.objects.len();
        haired += seen.objects.iter().any(|o| editor.document.scene.get(o.id.owner()).is_some_and(|w| o.id == w.id.hair())) as u64;
        flying += seen.objects.iter().any(|o| editor.document.scene.get(o.id.owner()).is_some_and(|w| o.id == w.id.cloud())) as u64;
        copied += seen.objects.iter().any(|o| editor.document.scene.get(o.id.owner()).is_some_and(|w| o.id == w.id.copy())) as u64;
        written += editor.document.scene.objects.iter().any(|o| o.letters().is_some()) as u64;
        combed += editor.document.scene.objects.iter().any(|o| o.is_combed()) as u64;
        let bodies = seen.objects.iter().take(own).zip(&editor.document.scene.objects);
        moved += bodies.clone().any(|(a, b)| a != b) as u64;
        cuts += seen.objects.iter().zip(&editor.document.scene.objects).any(|(a, b)| a.hidden && !b.hidden) as u64;
        for o in &seen.objects {
            let (t, points) = (o.transform, o.mesh.positions());
            let valid = [t.position, t.rotation].iter().chain(points).all(|v| v.is_finite());
            assert!(valid, "semilla {seed}, evento {events}: la física ha roto {}", o.name);
        }
        // Las claves de un hijo son respecto a su padre: aquí, ya en el mundo.
        let world = editor.document.scene.loose();
        for o in &editor.document.scene.objects {
            let t = o.transform;
            let valid = [t.position, t.rotation, t.scale].iter().all(|v| v.is_finite());
            assert!(valid, "semilla {seed}, evento {events}: {} tiene {t:?}", o.name);
            if o.motion.at(editor.document.frame()).is_some()
                && let Some(values) = world.get(o.id).and_then(|w| w.motion.at(editor.document.frame()))
            {
                let near = |(a, b): (&f32, &f32)| (a - b).abs() <= 1e-4 * (1.0 + b.abs());
                // Con padres, los ángulos pueden ser otros para el mismo giro.
                let same = if o.parent().is_none() { values == t.to_values() } else { values[..3].iter().zip(&t.to_values()[..3]).all(near) };
                assert!(same, "semilla {seed}, evento {events}: {} no está donde dice su animación", o.name);
            }
            let ordered = o.bones().iter().enumerate().all(|(i, b)| b.parent().is_none_or(|p| p < i) && b.turn.is_finite());
            assert!(ordered, "semilla {seed}, evento {events}: huesos de {}", o.name);
            let (shown, base) = (o.mesh.positions().len(), o.base().positions().len());
            assert!(o.modifiers().is_active() || shown == base, "semilla {seed}, evento {events}: postura de {}", o.name);
            let mesh = &o.mesh;
            let finite = mesh.positions().iter().all(|p| p.is_finite());
            assert!(finite, "semilla {seed}, evento {events}: malla de {}", o.name);
            let finite = mesh.uvs().is_none_or(|u| u.iter().flatten().flatten().all(|c| c.is_finite()));
            assert!(finite, "semilla {seed}, evento {events}: UV de {}", o.name);
        }
        // Subdividir sin fin solo mediría el tamaño de la malla.
        let triangles: usize =
            editor.document.scene.objects.iter().map(|o| o.mesh.triangles().len()).sum();
        if triangles > 1_500_000 || editor.document.scene.objects.len() > 300 {
            editor.replace(chaos_scene(), None);
        }
        let now = memory_use();
        if now > peak {
            peak = now;
            most = seen.objects.iter().map(|o| o.mesh.triangles().len()).sum::<usize>();
        }
        boned += editor.document.scene.objects.iter().any(|o| !o.bones().is_empty()) as u64;
    }
    for key in [Key::Escape; 3] {
        editor.event(Event::Key(key, Modifiers::default()));
    }
    let end = editor.document.scene.clone();
    let mut steps = 0;
    while editor.document.undo() {
        steps += 1;
    }
    for _ in 0..steps {
        assert!(editor.document.redo());
    }
    assert!(editor.document.scene == end, "rehacer no devuelve la misma escena");
    println!("caos (semilla {seed}): {events} eventos, {frames} fotogramas ({boned} con huesos, {moved} con física, {cuts} con cortes, {haired} con pelo, {combed} peinado, {flying} con partículas, {copied} con clones, {written} con texto), {used} controles y {shaded} materiales usados, {curved} curvas, {broken} roturas, {coded} scripts, {played} partidas, pico {} MB con {most} triángulos", mb(peak));
}

impl Random {
    /// Copia con unos pocos bytes cambiados, añadidos o perdidos.
    fn damage(&mut self, good: &[u8]) -> Vec<u8> {
        let mut bad = good.to_vec();
        for _ in 0..1 + self.next(4) {
            let i = self.next(bad.len() as u32) as usize;
            match self.next(3) {
                0 => bad[i] = self.next(256) as u8,
                1 => bad.truncate(i.max(1)),
                _ => bad.insert(i, self.next(256) as u8),
            }
        }
        bad
    }
}

/// Archivos alterados al azar: siempre un error o una escena que se puede usar.
fn damaged_files(limit: Duration, seed: u64) {
    let mut r = Random(seed);
    let path = std::env::temp_dir().join(format!("edilpir-stress-{}.edil", std::process::id()));
    let mut scene = Scene::default();
    let textured = chaos_scene().objects[3].clone();
    let mut mapped = edilpir_geometry::EditMesh::from(&*textured.mesh);
    mapped.unwrap(&[], edilpir_geometry::Unwrap::Box);
    let id = scene.adopt(&textured);
    let block = scene.get_mut(id).expect("cubo");
    block.set_base(Arc::new(mapped.to_mesh().expect("malla"))).expect("malla");
    scene.world.sky = Sky::Air;
    let ring = scene.add("Toro", Arc::new(torus(1.0, 0.3, 6, 4)), true);
    let map = textured.texture.clone();
    ring.maps = Maps { relief: map.clone().map(|t| t.as_relief()), roughness: map.clone(), metallic: map };
    ring.set_key(0);
    ring.transform.rotation.y = 2.0;
    ring.set_key(12);
    let bone = |parent, x: f32| {
        let mut bone = Bone::new("Hueso", parent, vec3(x, 0.0, 0.0), vec3(x + 1.0, 0.0, 0.0));
        bone.turn = vec3(0.0, 0.5, 0.0);
        bone
    };
    ring.set_bones(vec![bone(None, -1.0), bone(Some(0), 0.0)]).expect("huesos");
    ring.key_bones(3);
    let touch = WeightStroke { center: vec3(1.0, 0.0, 0.0), radius: 0.7, bone: 1, amount: 0.6, mode: WeightMode::Add };
    assert!(ring.paint_weights(&[touch]));
    scene.timeline.camera.set(5, [0.0, 1.0, 0.0, 4.0, 0.5, 0.3]);
    scene.timeline.camera.set_slope(5, 3, Side::Out, Some(0.7));
    let step = |op, links| Node { op, mode: 0, links, values: [0.5; 12], at: [0.0; 2] };
    let alone = [u32::MAX; 6];
    let two = |a, b| [a, b, u32::MAX, u32::MAX, u32::MAX, u32::MAX];
    // Imagen, distancia, desenfoque según la distancia y resultado.
    // Y algo del montaje, un objeto y una máscara, con claves en el desenfoque.
    let steps = [
        step(1, alone), step(2, alone), step(13, two(0, 1)), step(19, alone), step(20, alone), step(21, two(4, u32::MAX)),
        step(8, two(2, 3)), step(0, two(6, u32::MAX)),
    ];
    let mut moves = scene.timeline.moves().clone();
    moves[2].set(0, [0.5; 12]);
    moves[2].set(9, [0.8; 12]);
    scene.timeline.compose(&steps, moves).expect("composición");
    scene.pose(0.0);
    let cloth = &mut scene.objects.last_mut().expect("toro");
    let cloth = Shared::make_mut(cloth);
    cloth.physics = Physics::new(PhysicsKind::Cloth);
    let base = cloth.base().clone();
    cloth.set_pins(&base.positions()[..5]);
    let node = |op, link| Node { op, mode: 0, links: [link; 6], values: [0.5; 12], at: [0.0; 2] };
    let mut end = node(0, u32::MAX);
    end.links[0] = 0;
    cloth.set_nodes(&[node(4, u32::MAX), end]).expect("nodos");
    cloth.set_acts(&[node(2, u32::MAX), Node { links: [0, u32::MAX, u32::MAX, u32::MAX, u32::MAX, u32::MAX], ..node(24, 0) }]).expect("comportamiento");
    let hair = cloth.fitting_hair();
    cloth.set_hair(Some(Hair { count: 300, ..hair }));
    cloth.set_scalp(&base.positions()[..20]);
    let center = base.positions()[0].to_array();
    let dab = Dab { center, radius: 1.0, way: [0.0, 0.3, 0.1], amount: 0.7, kind: Comb::Lean };
    assert!(cloth.comb(&[dab]));
    cloth.set_swarm(Some(Swarm::default()));
    cloth.set_clones(Some(Clones::default()));
    if let Some(font) = edilpir_platform::font_file() {
        scene.add_letters(font, Letters { steps: 1, ..Letters::default() }, "Ñu").expect("texto");
    }
    for kind in [CurveKind::Tube, CurveKind::Solid] {
        let (name, curve, knots) = starting(kind);
        scene.add_curve(name, Curve { steps: 1, sides: 3, ..curve }, knots).expect("curva");
    }
    let last = Shared::make_mut(scene.objects.last_mut().expect("curva"));
    last.key_material(2);
    last.key_material(9);
    scene.key_world(4);
    scene.world.wind = 3.0;
    let mut sound = beep(3);
    (sound.skip, sound.keep, sound.rise, sound.fall) = (0.2, 1.0, 0.1, 0.3);
    scene.add_sound(sound).expect("sonido");
    montage(&mut scene, &stored_png(2, 2, &[0, 255, 0, 0, 0, 255, 0, 0, 0, 0, 255, 255, 255, 255]));
    let glass = scene.add("Agua", Arc::new(torus(0.5, 0.2, 5, 4)), true);
    glass.physics = Physics::new(PhysicsKind::Liquid);
    save(&scene, &path).expect("guardar");
    let good = std::fs::read(&path).expect("leer");
    let (start, mut tried, mut accepted) = (Instant::now(), 0, 0);
    while start.elapsed() < limit / 3 {
        let bad = r.damage(&good);
        std::fs::write(&path, &bad).expect("escribir");
        tried += 1;
        if let Ok(loaded) = load(&path) {
            save(&loaded, &path).expect("guardar");
            assert!(std::fs::read(&path).expect("leer") == good, "semilla {seed}: datos perdidos");
            accepted += 1;
        }
    }
    let _ = std::fs::remove_file(&path);
    damaged_models(&scene, limit / 3, &mut r);
    second_opinion(&good, limit / 3, &mut r);
    println!("archivos (semilla {seed}): {tried} dañados, {accepted} con todos sus datos intactos");
}

/// Compilador de Pascal que haya en el equipo, si hay: el que diga `EDILPIR_FPC` o el
/// de su carpeta habitual.
fn pascal() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("EDILPIR_FPC") {
        return Some(path.into());
    }
    let places = if cfg!(windows) { &["C:/FPC"][..] } else { &["/usr/bin/fpc", "/usr/local/bin/fpc"] };
    places.iter().map(PathBuf::from).filter(|p| p.exists()).find_map(|place| {
        if place.is_file() {
            return Some(place);
        }
        let versions = std::fs::read_dir(place).ok()?.flatten();
        let compiler = |v: std::fs::DirEntry| v.path().join("bin/i386-win32/ppcrossx64.exe");
        versions.map(compiler).filter(|p| p.is_file()).max()
    })
}

/// Compilador de Fortran: el que diga `EDILPIR_FORTRAN` o el de su carpeta habitual.
fn fortran() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("EDILPIR_FORTRAN") {
        return Some(path.into());
    }
    let places = if cfg!(windows) {
        &["C:/msys64/ucrt64/bin/gfortran.exe", "C:/msys64/mingw64/bin/gfortran.exe"][..]
    } else {
        &["/usr/bin/gfortran", "/usr/local/bin/gfortran", "/opt/homebrew/bin/gfortran"]
    };
    places.iter().map(PathBuf::from).find(|p| p.is_file())
}

/// Compara el cielo con `tools/cielo.f90`, que hace las mismas cuentas despacio y con
/// mucha más precisión.
fn sky_reference() {
    let pool = Pool::with_all_cores();
    let once = median(|| drop(Air::new(0.5, 1.0, None, &pool)));
    let mut air = Some(Air::new(0.5, 1.0, None, &pool));
    let again = median(|| air = Some(Air::new(0.4, 1.0, air.take(), &pool)));
    println!("cielo    otra bruma {once:.1} ms | mover el sol {again:.1} ms");
    let Some(compiler) = fortran() else {
        return println!("cielo: sin comparar, no se encuentra gfortran");
    };
    let folder = std::env::temp_dir().join(format!("edilpir-cielo-{}", std::process::id()));
    std::fs::create_dir_all(&folder).expect("carpeta");
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tools/cielo.f90");
    let tool = folder.join(format!("cielo{}", std::env::consts::EXE_SUFFIX));
    // En Windows sus propias bibliotecas están junto al compilador.
    let mut path = compiler.parent().unwrap_or(Path::new("")).as_os_str().to_owned();
    path.push(if cfg!(windows) { ";" } else { ":" });
    path.push(std::env::var_os("PATH").unwrap_or_default());
    let mut build = Command::new(&compiler);
    build.args(["-std=f2018", "-O3", "-Wall", "-Wextra", "-Werror", "-fopenmp"]);
    if cfg!(windows) {
        build.arg("-static");
    }
    let built = build.arg("-J").arg(&folder).arg("-o").arg(&tool).arg(source).env("PATH", path).output().expect("gfortran");
    assert!(built.status.success(), "{}", String::from_utf8_lossy(&built.stderr));
    // Mediodía, tarde, ocaso, crepúsculo y aire sucio.
    for (sun, haze) in [(1.0, 1.0), (0.3, 1.0), (0.1, 3.0), (0.03, 1.0), (0.0, 1.0), (-0.05, 0.0), (-0.08, 1.0), (0.3, 10.0)] {
        let air = Air::new(sun, haze, None, &pool);
        let told = Command::new(&tool).args([sun.to_string(), haze.to_string()]).output().expect("cielo");
        let told = String::from_utf8_lossy(&told.stdout);
        let real: Vec<f32> = told.split_ascii_whitespace().map(|w| w.parse().expect("número")).collect();
        assert_eq!(real.len(), (22 * 22 + 1) * 3, "el patrón no ha terminado");
        // Lo que no llega a una milésima de lo más claro no se ve.
        let faint = real[..22 * 22 * 3].iter().fold(0f32, |a, &b| a.max(b)) * 1e-3;
        let (mut sum, mut worst) = (0.0, 0f32);
        for (i, expected) in real[..22 * 22 * 3].iter().enumerate() {
            let (y, x, c) = (i / 66 * 3, i / 3 % 22 * 3, i % 3);
            let wrong = (air.colors[y * 64 + x][c] - expected).abs() / (expected + faint);
            sum += wrong;
            worst = worst.max(wrong);
        }
        let mean = sum / (22.0 * 22.0 * 3.0);
        let direct = (0..3).map(|c| (air.sun[c] - real[22 * 22 * 3 + c]).abs()).fold(0f32, f32::max);
        println!(
            "cielo    sol {sun:>5} bruma {haze:>2} | error medio {:.2} %, mayor {:.1} % | luz del sol {direct:.5}",
            mean * 100.0, worst * 100.0
        );
        assert!(mean < 0.02 && worst < 0.1 && direct < 0.01);
    }
    let _ = std::fs::remove_dir_all(folder);
}

fn crc32(data: &[u8]) -> u32 {
    !data.iter().fold(!0, |sum, &byte| {
        (0..8).fold(sum ^ byte as u32, |c, _| if c & 1 != 0 { c >> 1 ^ 0xEDB8_8320 } else { c >> 1 })
    })
}

/// Compara el lector con `tools/revisor.pas`, escrito aparte. Los archivos llevan datos
/// cambiados y el CRC rehecho: solo se notan si se comprueba lo que dicen.
fn second_opinion(good: &[u8], limit: Duration, r: &mut Random) {
    let Some(compiler) = pascal() else {
        return println!("revisor: sin comparar, no se encuentra Free Pascal");
    };
    let folder = std::env::temp_dir().join(format!("edilpir-revisor-{}", std::process::id()));
    std::fs::create_dir_all(&folder).expect("carpeta");
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tools/revisor.pas");
    let mut out = std::ffi::OsString::from("-FE");
    out.push(&folder);
    let built = Command::new(compiler).arg("-O3").arg("-Xs").arg(out).arg(source).output().expect("Free Pascal");
    assert!(built.status.success(), "{}", String::from_utf8_lossy(&built.stdout));
    let tool = folder.join(format!("revisor{}", std::env::consts::EXE_SUFFIX));
    let ask = |files: &[PathBuf]| {
        let told = Command::new(&tool).arg("-b").args(files).output().expect("revisor");
        let told = String::from_utf8_lossy(&told.stdout).into_owned();
        let lines: Vec<String> = told.lines().map(String::from).collect();
        assert!(lines.len() == files.len(), "el revisor no ha terminado: {told}");
        lines
    };

    // Dónde empieza cada bloque y cuánto mide lo que contiene.
    let mut blocks = Vec::new();
    let mut at = 12;
    while at < good.len() {
        let size = u64::from_le_bytes(good[at + 4..at + 12].try_into().expect("longitud")) as usize;
        if size > 0 && &good[at..at + 4] != b"IMAG" {
            blocks.push((at, size));
        }
        at += size + 16;
    }
    let files: Vec<PathBuf> = (0..100).map(|i| folder.join(format!("{i}.edil"))).collect();
    std::fs::write(&files[0], good).expect("escribir");
    let own = ask(&files[..1]);
    assert!(own[0].starts_with("bien: "), "{}", own[0]);

    let (start, mut tried, mut accepted) = (Instant::now(), 0, 0);
    while start.elapsed() < limit {
        for file in &files {
            let mut bad = good.to_vec();
            for _ in 0..1 + r.next(2) {
                let (at, size) = blocks[r.next(blocks.len() as u32) as usize];
                let body = at + 12..at + 12 + size;
                let odd = [0, 1, 2, 3, 4, 200, u32::MAX, f32::NAN.to_bits(), (-1f32).to_bits(), 1 << 31];
                match r.next(3) {
                    0 => bad[body.start + r.next(size as u32) as usize] = r.next(256) as u8,
                    _ => {
                        let word = body.start + r.next(size as u32 / 4) as usize * 4;
                        let value = odd[r.next(odd.len() as u32) as usize];
                        bad[word..word + 4].copy_from_slice(&value.to_le_bytes());
                    }
                }
                let sum = crc32(&[&bad[at..at + 4], &bad[body.clone()]].concat());
                bad[body.end..body.end + 4].copy_from_slice(&sum.to_le_bytes());
            }
            std::fs::write(file, bad).expect("escribir");
        }
        for (file, told) in files.iter().zip(ask(&files)) {
            let fine = !told.starts_with("mal: ");
            let agree = match load(file) {
                Ok(_) => fine,
                // El revisor no calcula los modificadores.
                Err(e) => !fine || ["demasiados", "no es finito", "no son válidos"].iter().any(|t| e.contains(t)),
            };
            assert!(agree, "no coinciden en {}: {told:?} y {:?}", file.display(), load(file).err());
            tried += 1;
            accepted += fine as u32;
        }
    }
    let _ = std::fs::remove_dir_all(&folder);
    println!("revisor: {tried} archivos con datos cambiados, los dos lectores de acuerdo en todos ({accepted} válidos)");
}

/// Un modelo de otro programa puede venir mal: se rechaza o se puede usar.
fn damaged_models(scene: &Scene, limit: Duration, r: &mut Random) {
    let folder = std::env::temp_dir().join(format!("edilpir-stress-{}", std::process::id()));
    std::fs::create_dir_all(&folder).expect("carpeta");
    for name in ["modelo.glb", "modelo.obj"] {
        let path = folder.join(name);
        edilpir_exchange::export(scene, &path).expect("exportar");
        let good = std::fs::read(&path).expect("leer");
        let (start, mut tried, mut accepted) = (Instant::now(), 0, 0);
        while start.elapsed() < limit / 2 {
            std::fs::write(&path, r.damage(&good)).expect("escribir");
            tried += 1;
            if let Ok(imported) = edilpir_exchange::import(&path) {
                let mut editor = Editor::new(imported.scene);
                editor.draw(64, 64, 1.0);
                accepted += 1;
            }
        }
        println!("{name}: {tried} dañados, {accepted} se abren y se dibujan");
    }
    let _ = std::fs::remove_dir_all(&folder);
}
