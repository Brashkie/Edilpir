//! Frontera con el núcleo en Zig (`native/*.zig`) y C (`native/image.c`).
//!
//! Las estructuras siguen la ABI de C y deben coincidir con las nativas. Se
//! llama por baldosas o filas completas, nunca por píxel.

pub mod behave;
pub mod bvh;
pub mod compose;
pub mod files;
pub mod geometry;
pub mod hair;
pub mod swarm;
pub mod clones;
pub mod curve;
pub mod shatter;
pub mod obj;
pub mod montage;
pub mod pack;
pub mod physics;
pub mod raster;
pub mod reach;
pub mod render;
pub mod sculpt;
pub mod select;
pub mod shader;
pub mod skeleton;
pub mod sky;
pub mod sound;
pub mod tasks;
pub mod view;
pub mod walk;
pub mod gait;

/// Hijos por nodo; debe coincidir con `width` en `trace.zig`.
pub const WIDTH: usize = 8;
pub const LEAF: u32 = 0x8000_0000;
pub const EMPTY: u32 = u32::MAX;
/// Lado de la tabla del cielo.
pub const SKY_SIZE: usize = 64;
/// Profundidad máxima de BVH que admite la pila del recorrido.
pub const MAX_DEPTH: usize = 80;

pub const PATTERN_CHECKER: u32 = 1;
pub const PATTERN_NOISE: u32 = 2;
pub const PATTERN_IMAGE: u32 = 3;

/// Nodo de BVH con `WIDTH` hijos. Un hijo es un nodo, una hoja (`LEAF | índice`)
/// o `EMPTY`. La raíz es el nodo 0.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Node {
    pub lo: [[f32; WIDTH]; 3],
    pub hi: [[f32; WIDTH]; 3],
    pub child: [u32; WIDTH],
    pub pad: [u32; WIDTH],
}

#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct Tri4 {
    pub v0: [[f32; 4]; 3],
    pub e1: [[f32; 4]; 3],
    pub e2: [[f32; 4]; 3],
    pub id: [u32; 4],
}

#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Blas {
    pub nodes: *const Node,
    pub tris: *const Tri4,
    pub indices: *const [u32; 3],
    pub normals: *const [f32; 3],
    /// Por triángulo, o nulo.
    pub uvs: *const [[f32; 2]; 3],
}

// SAFETY: solo señala datos que nadie cambia; leerlos es cosa de `render`.
unsafe impl Send for Blas {}
unsafe impl Sync for Blas {}

/// Color de una superficie, con su dibujo.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Look {
    /// Píxeles R, G, B y uno libre en sRGB; solo se leen con `PATTERN_IMAGE`.
    pub texels: *const u32,
    pub color: [f32; 3],
    /// 0, `PATTERN_CHECKER`, `PATTERN_NOISE` o `PATTERN_IMAGE`.
    pub pattern: u32,
    pub second: [f32; 3],
    pub scale: f32,
    pub width: u32,
    pub height: u32,
    pub mapped: u32,
    /// Todo lo de los nodos lo pone `shader::attach`.
    pub nodes: *const shader::Node,
    pub count: u32,
    pub fine: f32,
    pub masks: shader::Masks,
}

impl Look {
    /// Solo vale mientras vivan la imagen y los nodos. Con imagen no hay otro dibujo.
    pub fn new(
        pattern: u32,
        color: [f32; 3],
        second: [f32; 3],
        scale: f32,
        mapped: bool,
        image: Option<raster::Level>,
        nodes: &[shader::Node],
    ) -> Look {
        let mut look = Look {
            texels: image.map_or(std::ptr::null(), |i| i.texels),
            color,
            pattern: if image.is_some() { PATTERN_IMAGE } else { pattern },
            second,
            scale,
            width: image.map_or(0, |i| i.width),
            height: image.map_or(0, |i| i.height),
            mapped: mapped as u32,
            nodes: std::ptr::null(),
            count: 0,
            fine: 0.0,
            masks: shader::Masks::default(),
        };
        shader::attach(&mut look, nodes);
        look
    }
}

/// Tramo horizontal de píxeles de un triángulo, en el espacio de su objeto.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Span {
    pub look: Look,
    pub eye: [f32; 3],
    pub direction: [f32; 3],
    pub step: [f32; 3],
    pub normal: [f32; 3],
    /// De punto del objeto a U y V: tres factores y un término.
    pub uv: [[f32; 4]; 2],
    pub average: [f32; 3],
    pub fade: f32,
    pub level: f32,
}

/// Imagen con datos en vez de colores, o `Map::NONE`.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Map {
    pub texels: *const u32,
    pub width: u32,
    pub height: u32,
}

// SAFETY: solo señalan datos que nadie cambia; leerlos es cosa de `render`.
unsafe impl Send for Instance {}
// SAFETY: como `Instance`.
unsafe impl Send for Map {}
// SAFETY: como `Instance`.
unsafe impl Sync for Map {}

impl Map {
    pub const NONE: Map = Map { texels: std::ptr::null(), width: 0, height: 0 };
}

#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Instance {
    pub blas: *const Blas,
    pub look: Look,
    pub relief: Map,
    pub rough_map: Map,
    pub metal_map: Map,
    pub relief_strength: f32,
    pub to_local: [[f32; 3]; 4],
    pub metallic: f32,
    pub roughness: f32,
    pub emission: f32,
    pub glass: f32,
    pub ior: f32,
    /// Lo pone el núcleo, igual que `to_local`.
    pub light_density: f32,
    pub smooth: u32,
}

/// Sumas acumuladas de un píxel.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(C)]
pub struct Pixel {
    pub color: [f32; 3],
    pub count: f32,
    pub albedo: [f32; 3],
    pub depth: f32,
    pub normal: [f32; 3],
    /// Cuántas veces no era el cielo.
    pub hits: f32,
    /// Suma de los cuadrados de la luminosidad de cada muestra: cuánto varían.
    pub square: f32,
}

type Paint = unsafe extern "C" fn(*const Span, *const f32, u32, *mut u32);
/// Un juego de núcleos compilado para un nivel de CPU.
pub struct Kernels {
    pub name: &'static str,
    /// (tramo, distancias, cantidad, colores)
    pub paint: Paint,
    pub(crate) lit: raster::Draw,
    pub raster: &'static raster::Table,
    pub render: render::Table,
}

macro_rules! level {
    ($constant:ident, $name:literal, $trace:ident, $paint:ident, $lit:ident, $raster:ident, $prepare:ident, $filter:ident, $resolve:ident, $develop:ident) => {
        unsafe extern "C" {
            fn $trace(s: *const render::Scene, x0: u32, y0: u32, x1: u32, y1: u32, n: u32, p: *mut Pixel);
            static $raster: raster::Table;
            fn $paint(s: *const Span, d: *const f32, n: u32, o: *mut u32);
            fn $lit(c: *const std::ffi::c_void, x0: u32, y0: u32, x1: u32, y1: u32);
            fn $prepare(
                p: *const Pixel, l: *mut f32, g: *mut f32, w: i32, p4: i32, y0: i32, y1: i32,
                n: f32,
            );
            fn $filter(
                i: *const f32, g: *const f32, o: *mut f32, w: i32, h: i32, p4: i32, y0: i32,
                y1: i32, s: i32, t: f32,
            );
            fn $resolve(
                p: *const Pixel, l: *const f32, o: *mut u32, w: i32, p4: i32, y0: i32, y1: i32,
                e: f32,
            );
            fn $develop(p: *const Pixel, l: *const f32, o: *mut [f32; 4], w: i32, p4: i32, y0: i32, y1: i32);
        }
        static $constant: Kernels = Kernels {
            name: $name,
            paint: $paint,
            lit: $lit,
            // SAFETY: tabla constante, con la misma forma que en `raster.zig`.
            raster: unsafe { &$raster },
            render: render::Table { trace: $trace, prepare: $prepare, filter: $filter, resolve: $resolve, develop: $develop },
        };
    };
}

level!(BASE, "base", edilpir_trace_base, edilpir_paint_base, edilpir_lit_base, edilpir_raster_base, edilpir_prepare_base, edilpir_filter_base, edilpir_resolve_base, edilpir_develop_base);
#[cfg(target_arch = "x86_64")]
level!(V3, "avx2", edilpir_trace_v3, edilpir_paint_v3, edilpir_lit_v3, edilpir_raster_v3, edilpir_prepare_v3, edilpir_filter_v3, edilpir_resolve_v3, edilpir_develop_v3);

/// Niveles que admite esta CPU, del más básico al mejor.
pub fn supported() -> Vec<&'static Kernels> {
    #[allow(unused_mut)] // solo crece en x86-64
    let mut levels = vec![&BASE];
    #[cfg(target_arch = "x86_64")]
    {
        // Todo lo que `x86_64_v3` permite usar al compilador.
        let v3 = is_x86_feature_detected!("avx2")
            && is_x86_feature_detected!("fma")
            && is_x86_feature_detected!("bmi1")
            && is_x86_feature_detected!("bmi2")
            && is_x86_feature_detected!("lzcnt")
            && is_x86_feature_detected!("movbe")
            && is_x86_feature_detected!("f16c");
        if v3 {
            levels.push(&V3);
        }
    }
    levels
}

pub fn best() -> &'static Kernels {
    static BEST: std::sync::OnceLock<&Kernels> = std::sync::OnceLock::new();
    BEST.get_or_init(|| supported().last().unwrap())
}

#[cfg(test)]
mod tests {
    /// Las pruebas escritas en Zig, con lo que solo se ve desde dentro.
    #[test]
    fn native_tests_pass() {
        let zig = std::env::var("ZIG").unwrap_or_else(|_| "zig".into());
        let cache = std::path::Path::new(env!("OUT_DIR")).join("zig-test");
        let start = |file: &'static str| {
            let child = std::process::Command::new(&zig)
                .args(["test", file, "-lc"])
                // Las piezas en C y ensamblador van a todas: muchas las usan de paso.
                .args(["closest.c", "layers.c", "compose.c"])
                .args(if cfg!(target_arch = "x86_64") { &["drift.S", "crc.S"][..] } else { &[] })
                .arg("--cache-dir")
                .arg(&cache)
                .current_dir(concat!(env!("CARGO_MANIFEST_DIR"), "/native"))
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::piped())
                .spawn();
            (file, child.expect("Zig"))
        };
        let mut failed = Vec::new();
        for (file, child) in ["raster.zig", "stage.zig", "lit.zig", "glow.zig", "library.zig", "solid.zig", "sky.zig", "unique.zig", "trace.zig", "shader.zig", "graph.zig", "render.zig", "shape.zig", "sculpt.zig", "stroke.zig", "rig.zig", "outline.zig", "files.zig", "skeleton.zig", "bind.zig", "scene.zig", "ui.zig", "physics.zig", "collide.zig", "montage.zig", "select.zig", "reach.zig", "tasks.zig", "timeline.zig", "bvh.zig", "menus.zig", "gizmo.zig", "strands.zig", "comb.zig", "sparks.zig", "drift.zig", "distance.zig", "lens.zig", "shatter.zig", "curve.zig", "compose.zig", "track.zig", "skin.zig", "view.zig", "hull.zig", "reduce.zig", "remesh.zig", "around.zig"].map(start) {
            let output = child.wait_with_output().unwrap();
            if !output.status.success() {
                failed.push(format!("{file}: {}", String::from_utf8_lossy(&output.stderr)));
            }
        }
        assert!(failed.is_empty(), "{}", failed.join("\n"));
    }
}
