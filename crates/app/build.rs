//! Mete el icono en `edilpir.exe`: convierte `edilpir.ico` en un archivo de
//! recursos `.res`, que el enlazador de Windows admite tal cual.

use std::{env, fs, path::Path};

const ICON: u16 = 3;
const GROUP: u16 = 14;

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=edilpir.ico");
    if env::var("CARGO_CFG_TARGET_ENV").as_deref() != Ok("msvc") {
        return;
    }
    let ico = fs::read("edilpir.ico").expect("falta crates/app/edilpir.ico");
    let out = Path::new(&env::var("OUT_DIR").unwrap()).join("edilpir.res");
    fs::write(&out, resources(&ico)).unwrap();
    println!("cargo:rustc-link-arg-bin=edilpir={}", out.display());
}

fn resources(ico: &[u8]) -> Vec<u8> {
    let long = |at: usize| u32::from_le_bytes(ico[at..at + 4].try_into().unwrap()) as usize;
    let count = u16::from_le_bytes([ico[4], ico[5]]);
    let mut res = Vec::new();
    // Todo `.res` empieza por un recurso vacío.
    add(&mut res, 0, 0, &[]);
    let mut group = ico[..6].to_vec();
    for i in 0..count {
        // Tamaño, colores y bytes; después, dónde está la imagen dentro del `.ico`.
        let entry = 6 + 16 * i as usize;
        let (len, start) = (long(entry + 8), long(entry + 12));
        add(&mut res, ICON, i + 1, &ico[start..start + len]);
        // En el grupo, el sitio lo ocupa el número de la imagen.
        group.extend_from_slice(&ico[entry..entry + 12]);
        group.extend_from_slice(&(i + 1).to_le_bytes());
    }
    // El número 1 es el que carga la ventana y el que enseña el Explorador.
    add(&mut res, GROUP, 1, &group);
    res
}

fn add(res: &mut Vec<u8>, kind: u16, id: u16, data: &[u8]) {
    res.extend_from_slice(&(data.len() as u32).to_le_bytes());
    res.extend_from_slice(&32u32.to_le_bytes());
    for v in [0xffff, kind, 0xffff, id] {
        res.extend_from_slice(&v.to_le_bytes());
    }
    // Versión, permisos, idioma y demás, que no hacen falta.
    res.extend_from_slice(&[0; 16]);
    res.extend_from_slice(data);
    res.resize(res.len().next_multiple_of(4), 0);
}
