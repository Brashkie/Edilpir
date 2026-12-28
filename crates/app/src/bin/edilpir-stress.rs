//! Prueba de estrés: `edilpir-stress [objetos | malla | caos | archivos] [segundos] [semilla]`
//!
//! Sin argumentos las ejecuta todas. Termina con error si algo no se cumple.

use edilpir::{Editor, demo_scene};
use edilpir_geometry::{cube, torus};
use edilpir_math::vec3;
use edilpir_platform::{Button, Event, Key, Modifiers, memory_use};
use edilpir_scene::{Physics, PhysicsKind, Bone, Curves, Side, Maps, Pattern, Scene, Shared, Sky, Texture, WeightMode, WeightStroke, load, save, stored_png};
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
        [200, 700].into_iter().for_each(big_edit);
        [300, 1000].into_iter().for_each(big_sculpt);
        [300, 1000].into_iter().for_each(big_pose);
        big_weights(1000);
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
        "{name:<24} crear {create:>6.0} ms | vista {view:>6.1} | mover {moving:>6.1} | render: \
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

/// Modo edición: lo que tarda cada fotograma al mover y extruir toda la malla.
fn big_edit(n: u32) {
    let mut scene = Scene::default();
    let id = scene.add("Toro", Arc::new(torus(1.0, 0.4, n, n / 2)), true).id;
    let mut editor = Editor::new(scene);
    editor.document.select(Some(id));
    draw(&mut editor);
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
    let mut scene = Scene::default();
    let id = scene.add("Toro", Arc::new(torus(1.0, 0.4, n, n / 2)), true).id;
    let mut editor = Editor::new(scene);
    editor.document.select(Some(id));
    draw(&mut editor);
    let start = Instant::now();
    key(&mut editor, 'E');
    let enter = start.elapsed().as_secs_f64() * 1e3;
    let mut times = Vec::new();
    for (brush, name) in [('1', "inflar"), ('2', "suavizar"), ('3', "arrastrar")] {
        key(&mut editor, brush);
        // Sobre la parte de delante del toro.
        let (mut x, y) = (560, 560);
        let before = editor.document.scene.objects[0].mesh.clone();
        editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers: Modifiers::default() });
        let step = median(|| {
            x += 12;
            mouse(&mut editor, x, y);
            draw(&mut editor);
        });
        editor.event(Event::MouseUp { button: Button::Left, x, y });
        assert!(!Arc::ptr_eq(&before, &editor.document.scene.objects[0].mesh), "{name} no ha tocado la malla");
        times.push(format!("{name} {step:.1}"));
    }
    // Con detalle dinámico, cambiando además los triángulos.
    key(&mut editor, 'D');
    key(&mut editor, '1');
    let (mut x, y) = (560, 560);
    let before = editor.document.scene.objects[0].mesh.triangles().len();
    editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers: Modifiers::default() });
    let step = median(|| {
        x += 12;
        mouse(&mut editor, x, y);
        draw(&mut editor);
    });
    editor.event(Event::MouseUp { button: Button::Left, x, y });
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
    let image = Texture::new("Imagen", stored_png(2, 2, &raw)).expect("imagen");
    let block = Shared::make_mut(&mut scene.objects[3]);
    (block.material.pattern, block.texture) = (Pattern::Image, Some(Arc::new(image)));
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
    let near = |r: &mut Random, size: u32| (size / 2 + r.next(200)) as i32 - 100;
    for task in ['1', '2', '3'] {
        key(editor, task);
        for _ in 0..r.next(8) {
            let (x, y) = (near(r, size.0), near(r, size.1));
            let modifiers = Modifiers { ctrl: r.next(4) == 0, shift: r.next(4) == 0 };
            editor.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
            if r.next(2) == 0 {
                editor.event(Event::MouseMove { x: near(r, size.0), y: near(r, size.1), modifiers });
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
    control(editor, size, ["Tela", "Rígido", "Fijo"][r.next(3) as usize], 0, (0, 0));
    editor.event(Event::Key(Key::Space, Modifiers::default()));
    for _ in 0..r.next(12) {
        editor.draw(size.0 as usize, size.1 as usize, 1.0);
    }
    // A veces sus ajustes, o quedarse con el resultado.
    for _ in 0..r.next(3) {
        any_control(editor, r, size);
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

/// Uno cualquiera de los que se ven.
fn any_control(editor: &mut Editor, r: &mut Random, size: (u32, u32)) -> bool {
    let by = if r.next(3) == 0 { (r.next(200) as i32 - 100, r.next(60) as i32 - 30) } else { (0, 0) };
    control(editor, size, "", r.next(70) as usize, by)
}

/// Uso aleatorio sin pausa. La interfaz nunca debe fallar, la escena debe seguir
/// siendo válida y deshacerlo todo debe devolver el estado inicial del historial.
fn chaos(limit: Duration, seed: u64) {
    let mut r = Random(seed);
    let mut editor = Editor::new(chaos_scene());
    let (start, mut events, mut frames, mut peak) = (Instant::now(), 0u64, 0u64, 0);
    let (mut size, mut boned, mut moved, mut used) = ((900, 600), 0u64, 0u64, 0u64);
    while start.elapsed() < limit {
        for _ in 0..1 + r.next(6) {
            let (x, y) = (r.next(size.0 + 40) as i32 - 20, r.next(size.1 + 40) as i32 - 20);
            let modifiers = Modifiers { ctrl: r.next(6) == 0, shift: r.next(4) == 0 };
            let button = [Button::Left, Button::Left, Button::Middle, Button::Right][r.next(4) as usize];
            let keys = b"GRSXYZGRSXYZVFDNOSZY123AEIBKFMEIB123CACLTLTLTIIIEE12345E0123456789.-H12HXR3H3";
            let event = match r.next(13) {
                0 if r.next(4) == 0 => {
                    let keys = [Key::F2, Key::F3, Key::Up, Key::Down, Key::Left, Key::Right, Key::Pad('1'), Key::Pad('7'), Key::Pad('.')];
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
        moved += (seen != editor.document.scene) as u64;
        for o in &seen.objects {
            let (t, points) = (o.transform, o.mesh.positions());
            let valid = [t.position, t.rotation].iter().chain(points).all(|v| v.is_finite());
            assert!(valid, "semilla {seed}, evento {events}: la física ha roto {}", o.name);
        }
        for o in &editor.document.scene.objects {
            let t = o.transform;
            let valid = [t.position, t.rotation, t.scale].iter().all(|v| v.is_finite());
            assert!(valid, "semilla {seed}, evento {events}: {} tiene {t:?}", o.name);
            if let Some(values) = o.motion.at(editor.document.frame()) {
                let same = values == t.to_values();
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
        peak = peak.max(memory_use());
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
    println!("caos (semilla {seed}): {events} eventos, {frames} fotogramas ({boned} con huesos, {moved} con física), {used} controles usados, pico {} MB", mb(peak));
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
    scene.pose(0.0);
    let cloth = &mut scene.objects.last_mut().expect("toro");
    let cloth = Shared::make_mut(cloth);
    cloth.physics = Physics::new(PhysicsKind::Cloth);
    let base = cloth.base().clone();
    cloth.set_pins(&base.positions()[..5]);
    scene.world.wind = 3.0;
    save(&scene, &path).expect("guardar");
    let good = std::fs::read(&path).expect("leer");
    let (start, mut tried, mut accepted) = (Instant::now(), 0, 0);
    while start.elapsed() < limit / 2 {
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
    damaged_models(&scene, limit / 2, &mut r);
    println!("archivos (semilla {seed}): {tried} dañados, {accepted} con todos sus datos intactos");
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
