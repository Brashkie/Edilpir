//! Render y mediciones sin ventana.

use edilpir::{Orbit, Sequence, demo_scene, instances, is_project, load_scene, save_png};
use edilpir_geometry::torus;
use edilpir_pathtrace::PathTracer;
use edilpir_raster::{Image, Options, Renderer};
use edilpir_scene::{Linked, Scene};
use edilpir::guests::{Guests, Sight};
use edilpir::montage::Stage;
use edilpir_kernels::render::Steps;
use edilpir_kernels::tasks::Pool;
use std::collections::HashSet;
use std::path::Path;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::{Duration, Instant};

const USAGE: &str = "Uso:
  edilpir-cli render <salida.png> [archivo] [muestras]   Path tracing a 1920x1080 (64 muestras)
  edilpir-cli animate <salida> <archivo> [muestras]      Vídeo .mp4 o .avi, animación .gif o carpeta de imágenes (32 muestras)
  edilpir-cli convert <entrada> <salida>                 De .edil, .glb, .gltf u .obj a .edil, .glb u .obj
  edilpir-cli bench [archivo]                            Mide el rasterizador a 1920x1080
  edilpir-cli bench-render [archivo]                     Mide el path tracer a 1280x720
Los archivos pueden ser .edil, .glb, .gltf u .obj";

const WIDTH: usize = 1920;
const HEIGHT: usize = 1080;

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let load = |path: &str| load_scene(Path::new(path));
    let see = |path: &str| {
        let (mut scene, mut linked) = (load(path)?, Linked::default());
        linked.resolve(&mut scene, None);
        linked.problem().map_or(Ok(scene), |error| Err(error.to_owned()))
    };
    let result = match args[..] {
        ["render", output] => render(output, &demo_scene(), "64"),
        ["render", output, file] => see(file).and_then(|s| render(output, &s, "64")),
        ["render", output, file, samples] => see(file).and_then(|s| render(output, &s, samples)),
        ["animate", output, file] => load(file).and_then(|s| animate(output, &s, "32")),
        ["animate", output, file, samples] => load(file).and_then(|s| animate(output, &s, samples)),
        ["convert", input, output] => load(input).and_then(|s| {
            let output = Path::new(output);
            if is_project(output) {
                edilpir_scene::save(&s, output)
            } else {
                edilpir_exchange::export(&s.flattened()?, output)
            }
        }),
        ["bench"] => {
            // Un toro de n x n/2 cuadrados tiene n² triángulos.
            [100, 316, 1000, 2000].iter().for_each(|&n| bench(&single_torus(n)));
            Ok(())
        }
        ["bench", file] => see(file).map(|s| bench(&s)),
        ["bench-render"] => {
            bench_render("escena de ejemplo", &demo_scene());
            bench_render("toro de 1 M de triángulos", &single_torus(1000));
            Ok(())
        }
        ["bench-render", file] => see(file).map(|s| bench_render(file, &s)),
        _ => Err(USAGE.into()),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

fn single_torus(n: u32) -> Scene {
    let mut scene = Scene::default();
    scene.add("Toro", Arc::new(torus(1.0, 0.42, n, n / 2)), true);
    scene
}

fn frame_all(scene: &Scene) -> Orbit {
    Orbit::framing(Scene::bounds(&scene.objects))
}

fn count(samples: &str) -> Result<u32, String> {
    let error = "las muestras deben ser un número mayor que 0";
    samples.parse().ok().filter(|&n| n > 0).ok_or(error.into())
}

fn animate(output: &str, scene: &Scene, samples: &str) -> Result<(), String> {
    let (samples, start) = (count(samples)?, Instant::now());
    let pool = Arc::new(Pool::with_all_cores());
    let mut sequence =
        Sequence::new(scene, frame_all(scene), pool, Path::new(output), (WIDTH, HEIGHT), samples)?;
    while !sequence.advance(Duration::MAX)? {}
    let (images, place) = (sequence.count(), sequence.film().place().display());
    println!("{images} fotogramas en {place}, {:.1} s", start.elapsed().as_secs_f32());
    Ok(())
}

fn render(output: &str, scene: &Scene, samples: &str) -> Result<(), String> {
    let samples = count(samples)?;
    let start = Instant::now();
    let pool = Arc::new(Pool::with_all_cores());
    let mut tracer = PathTracer::new(pool.clone());
    tracer.set_scene(scene);
    let (nodes, camera) = (scene.timeline.steps_at(0.0), frame_all(scene).camera());
    let mut guests = Guests::default();
    guests.update(scene, &nodes, Sight { frame: 0, camera, size: (WIDTH, HEIGHT), stage: Stage::whole((WIDTH, HEIGHT)), fine: 0 }, &pool);
    if let Some(problem) = guests.problem() {
        return Err(problem.to_owned());
    }
    tracer.set_steps(Steps { nodes: &nodes, frame: 0, guests: guests.list() });
    tracer.set_view(camera, WIDTH, HEIGHT);
    while tracer.passes() < samples {
        tracer.advance(Duration::MAX);
    }
    let mut image = Image::default();
    tracer.resolve(true, 1.0, &mut image);
    println!("{samples} muestras en {:.1} s", start.elapsed().as_secs_f32());
    save_png(Path::new(output), &image)
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1e3
}

/// Gira la cámara alrededor de la escena y resume los tiempos por fotograma.
fn bench(scene: &Scene) {
    const WARM_UP: usize = 5;
    const MIN_FRAMES: usize = 15;
    const MAX_FRAMES: usize = 60;
    const BUDGET: Duration = Duration::from_secs(2);
    let triangles: usize = scene.objects.iter().map(|o| o.mesh.triangles().len()).sum();
    println!("\n{triangles} triángulos, {WIDTH}x{HEIGHT}");
    println!(
        "hilos  caras  fotogr.  mediana      p95      FPS   (vértices + triángulos + baldosas)"
    );
    let list = instances(scene, &HashSet::new(), &Pool::with_all_cores());
    for threads in [1, Pool::with_all_cores().threads()] {
        let mut renderer = Renderer::new(Arc::new(Pool::new(threads)));
        for cull_backfaces in [false, true] {
            let mut image = Image::new(WIDTH, HEIGHT);
            let mut orbit = frame_all(scene);
            let mut frames = Vec::with_capacity(MAX_FRAMES);
            let start = Instant::now();
            for i in 0..WARM_UP + MAX_FRAMES {
                if frames.len() >= MIN_FRAMES && start.elapsed() > BUDGET {
                    break;
                }
                orbit.rotate(6.5, 0.0);
                let options = Options { cull_backfaces, ..Default::default() };
                let stats = renderer.render(&list, &orbit.camera(), options, &mut image);
                if i >= WARM_UP {
                    frames.push(stats);
                }
            }
            frames.sort_by_key(|s| s.total());
            let median = &frames[frames.len() / 2];
            println!(
                "{:>5}  {}  {:>7}  {:>6.2} ms  {:>6.2} ms  {:>7.0}   ({:.2} + {:.2} + {:.2})",
                renderer.threads(),
                if cull_backfaces { "front" } else { "todas" },
                frames.len(),
                ms(median.total()),
                ms(frames[frames.len() * 95 / 100].total()),
                1e3 / ms(median.total()),
                ms(median.vertices),
                ms(median.triangles),
                ms(median.tiles),
            );
        }
    }
}

/// Mide la preparación, las muestras por segundo y el filtrado.
fn bench_render(name: &str, scene: &Scene) {
    const BUDGET: Duration = Duration::from_secs(3);
    const SIZE: (usize, usize) = (1280, 720);
    println!("\n{name}, {}x{}", SIZE.0, SIZE.1);
    println!("nivel  hilos  preparar  una pasada  M muestras/s  quitar ruido");
    let all = Pool::with_all_cores().threads();
    for level in edilpir_kernels::supported() {
        for threads in [1, all] {
            let mut tracer = PathTracer::with_kernels(Arc::new(Pool::new(threads)), level);
            let start = Instant::now();
            tracer.set_scene(scene);
            let prepare = start.elapsed();
            tracer.set_view(frame_all(scene).camera(), SIZE.0, SIZE.1);
            tracer.advance(Duration::MAX);
            let first = tracer.passes();
            let start = Instant::now();
            while tracer.passes() < first + 2 || start.elapsed() < BUDGET {
                tracer.advance(Duration::MAX);
            }
            let pass = start.elapsed() / (tracer.passes() - first);
            let mut image = Image::default();
            tracer.resolve(true, 1.0, &mut image);
            let start = Instant::now();
            tracer.resolve(true, 1.0, &mut image);
            let denoise = start.elapsed();
            println!(
                "{:<5}  {threads:>5}  {:>5.0} ms  {:>7.1} ms  {:>12.1}  {:>9.1} ms",
                level.name,
                ms(prepare),
                ms(pass),
                (SIZE.0 * SIZE.1) as f64 / pass.as_secs_f64() / 1e6,
                ms(denoise),
            );
        }
    }
}
