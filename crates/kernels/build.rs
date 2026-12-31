//! Compila los núcleos en Zig, C y ensamblador con Zig, para cualquier destino.

use std::path::Path;
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};

fn main() {
    println!("cargo:rerun-if-changed=native");
    println!("cargo:rerun-if-env-changed=ZIG");
    let var = |name: &str| std::env::var(name).unwrap_or_default();
    let (arch, os, env) =
        (var("CARGO_CFG_TARGET_ARCH"), var("CARGO_CFG_TARGET_OS"), var("CARGO_CFG_TARGET_ENV"));
    let target = match (os.as_str(), env.as_str()) {
        ("macos", _) => format!("{arch}-macos"),
        (_, "") => format!("{arch}-{os}"),
        _ => format!("{arch}-{os}-{env}"),
    };
    // Nombre del nivel y procesador mínimo que exige.
    let levels: &[(&str, &str)] = if arch == "x86_64" {
        &[("base", "x86_64"), ("v3", "x86_64_v3")]
    } else {
        &[("base", "baseline")]
    };

    let zig = std::env::var("ZIG").unwrap_or_else(|_| "zig".into());
    let out = var("OUT_DIR");
    let out = Path::new(&out);
    let run = |args: &[&str]| {
        let status = Command::new(&zig)
            .args(args)
            .env("ZIG_LOCAL_CACHE_DIR", out.join("zig-cache"))
            .status()
            .unwrap_or_else(|e| {
                panic!("no se pudo ejecutar `{zig}` ({e}). Instala Zig 0.14 o define ZIG")
            });
        assert!(status.success(), "falló: {zig} {}", args.join(" "));
    };

    // Cada archivo se compila aparte: varios a la vez, los que más tardan primero.
    let mut jobs: Vec<Vec<String>> = Vec::new();
    let owned = |args: &[&str]| args.iter().map(|a| a.to_string()).collect::<Vec<_>>();
    let pic = if os == "windows" { "-fno-PIC" } else { "-fPIC" };
    let library = out.join(if env == "msvc" { "edilpir_native.lib" } else { "libedilpir_native.a" });
    let _ = std::fs::remove_file(&library);
    let mut archive = vec!["ar".to_string(), "rcs".into(), library.display().to_string()];
    // Lo que no gana con instrucciones más anchas se compila una sola vez.
    // En las pruebas el núcleo comprueba cada índice y se detiene si algo falla. Los
    // archivos lo hacen siempre, porque leen datos de fuera.
    let mode = if var("PROFILE") == "debug" { "ReleaseSafe" } else { "ReleaseFast" };
    for (name, mode) in [("files", "ReleaseSafe"), ("av1", "ReleaseSafe"), ("core", mode)] {
        let object = out.join(format!("{name}.o")).display().to_string();
        let (source, emit) = (format!("native/{name}.zig"), format!("-femit-bin={object}"));
        let mcpu = format!("-mcpu={}", levels[0].1);
        let mut args = vec!["build-obj", &source, "-O", mode, "-fstrip"];
        args.extend(["-target", &target, &mcpu, &emit]);
        if os != "windows" {
            // Con la biblioteca de C, sus hilos son los del sistema y sirven para Rust.
            args.extend([pic, "-lc"]);
        }
        jobs.push(args.iter().map(|a| a.to_string()).collect());
        archive.push(object);
    }
    // Estos llevan dentro las dos versiones.
    for name in ["closest", "layers", "compose"] {
        let object = out.join(format!("{name}.o")).display().to_string();
        jobs.push(owned(&[
            "cc", "-c", &format!("native/{name}.c"), "-o", &object, "-target", &target, "-O3", "-std=c11",
            "-Wall", "-Wextra", "-Werror", "-ffreestanding", "-fno-math-errno", "-fno-sanitize=undefined", "-fstrict-aliasing",
            "-fno-stack-protector",
        ]));
        archive.push(object);
    }
    if arch == "x86_64" {
        let object = out.join("crc.o").display().to_string();
        jobs.push(owned(&["cc", "-c", "native/crc.S", "-o", &object, "-target", &target]));
        archive.push(object);
        if os == "linux" {
            let object = out.join("probe.o").display().to_string();
            jobs.push(owned(&["cc", "-c", "native/probe.S", "-o", &object, "-target", &target]));
            archive.push(object);
        }
        for name in ["taps", "drift"] {
            let object = out.join(format!("{name}.o")).display().to_string();
            jobs.push(owned(&["cc", "-c", &format!("native/{name}.S"), "-o", &object, "-target", &target, "-mcpu=x86_64_v3"]));
            archive.push(object);
        }
    }
    for (level, cpu) in levels {
        let mcpu = format!("-mcpu={cpu}");
        for (name, mode) in [("trace", "ReleaseFast"), ("raster", mode)] {
            let object = out.join(format!("{name}_{level}.o")).display().to_string();
            let emit = format!("-femit-bin={object}");
            let source = format!("native/{name}.zig");
            let mut args = vec!["build-obj", &source, "-O", mode, "-fstrip", "-target", &target, &mcpu, &emit];
            if os != "windows" {
                args.push(pic);
            }
            jobs.push(args.iter().map(|a| a.to_string()).collect());
            archive.push(object);
        }

        let object = out.join(format!("image_{level}.o")).display().to_string();
        let suffix = format!("-DSUFFIX=_{level}");
        let taps = if *level == "v3" { "-DVECTOR_TAPS" } else { "-UVECTOR_TAPS" };
        jobs.push(owned(&[
            "cc", "-c", "native/image.c", "-o", &object, "-target", &target, &mcpu, &suffix, taps, "-O3",
            "-std=c11", "-Wall", "-Wextra", "-Werror", "-ffreestanding", "-fno-math-errno",
            "-fno-sanitize=undefined", "-fno-stack-protector",
        ]));
        archive.push(object);
    }
    let next = AtomicUsize::new(0);
    // Más a la vez no caben en la memoria de un equipo pequeño.
    let workers = var("NUM_JOBS").parse().unwrap_or(1).clamp(1, 4);
    std::thread::scope(|scope| {
        for _ in 0..workers {
            scope.spawn(|| {
                while let Some(args) = jobs.get(next.fetch_add(1, Ordering::Relaxed)) {
                    run(&args.iter().map(String::as_str).collect::<Vec<_>>());
                }
            });
        }
    });
    run(&archive.iter().map(String::as_str).collect::<Vec<_>>());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=edilpir_native");
}
