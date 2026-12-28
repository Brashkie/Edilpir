//! Compila los núcleos en Zig, C y ensamblador con Zig, para cualquier destino.

use std::path::Path;
use std::process::Command;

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

    let pic = if os == "windows" { "-fno-PIC" } else { "-fPIC" };
    let library = out.join(if env == "msvc" { "edilpir_native.lib" } else { "libedilpir_native.a" });
    let _ = std::fs::remove_file(&library);
    let mut archive = vec!["ar".to_string(), "rcs".into(), library.display().to_string()];
    // Lo que no gana con instrucciones más anchas se compila una sola vez.
    // En las pruebas el núcleo comprueba cada índice y se detiene si algo falla. Los
    // archivos lo hacen siempre, porque leen datos de fuera.
    let mode = if var("PROFILE") == "debug" { "ReleaseSafe" } else { "ReleaseFast" };
    for (name, mode) in [("core", mode), ("files", "ReleaseSafe")] {
        let object = out.join(format!("{name}.o")).display().to_string();
        let (source, emit) = (format!("native/{name}.zig"), format!("-femit-bin={object}"));
        let mcpu = format!("-mcpu={}", levels[0].1);
        let mut args = vec!["build-obj", &source, "-O", mode, "-fstrip"];
        args.extend(["-target", &target, &mcpu, &emit]);
        if os != "windows" {
            // Con la biblioteca de C, sus hilos son los del sistema y sirven para Rust.
            args.extend([pic, "-lc"]);
        }
        run(&args);
        archive.push(object);
    }
    if arch == "x86_64" {
        let object = out.join("crc.o").display().to_string();
        run(&["cc", "-c", "native/crc.S", "-o", &object, "-target", &target]);
        archive.push(object);
    }
    for (level, cpu) in levels {
        let object = out.join(format!("trace_{level}.o")).display().to_string();
        let mut args = vec!["build-obj", "native/trace.zig", "-O", "ReleaseFast", "-fstrip"];
        let (emit, mcpu) = (format!("-femit-bin={object}"), format!("-mcpu={cpu}"));
        args.extend(["-target", &target, &mcpu, &emit]);
        if os != "windows" {
            args.push(pic);
        }
        run(&args);
        archive.push(object);

        let object = out.join(format!("raster_{level}.o")).display().to_string();
        let emit = format!("-femit-bin={object}");
        let mut args = vec!["build-obj", "native/raster.zig", "-O", mode, "-fstrip"];
        args.extend(["-target", &target, &mcpu, &emit]);
        if os != "windows" {
            args.push(pic);
        }
        run(&args);
        archive.push(object);

        let object = out.join(format!("image_{level}.o")).display().to_string();
        let suffix = format!("-DSUFFIX=_{level}");
        run(&[
            "cc", "-c", "native/image.c", "-o", &object, "-target", &target, &mcpu, &suffix, "-O3",
            "-std=c11", "-Wall", "-Wextra", "-Werror", "-ffreestanding", "-fno-math-errno",
            "-fno-sanitize=undefined", "-fno-stack-protector",
        ]);
        archive.push(object);
    }
    run(&archive.iter().map(String::as_str).collect::<Vec<_>>());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=edilpir_native");
}
