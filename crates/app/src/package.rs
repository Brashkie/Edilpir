//! Un juego como un programa que se abre solo: una copia de este mismo programa con la
//! escena detrás. Al arrancar mira si lleva una.

use edilpir_scene::{Scene, from_bytes, to_bytes};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;

/// Lo último del archivo. Antes van el tamaño del programa de los scripts y el de la escena,
/// el personaje y la cámara.
const MARK: &[u8; 16] = b"EDILPIR JUEGO 02";
const TAIL: usize = 16 + 8 + 8 + 4 + 24;
/// Más de lo que cabe en la memoria de nadie, para no pedirla si el final está roto.
const MOST: u64 = 1 << 32;

/// Lo que lleva un juego.
#[derive(Debug)]
pub struct Package {
    pub scene: Scene,
    /// Número del personaje, si lo hay.
    pub hero: Option<u32>,
    pub camera: [f32; 6],
    /// El que ejecuta sus scripts, o nada.
    pub program: Vec<u8>,
}

/// Escribe el juego junto a su sitio y lo mueve al acabar, para no dejar medio programa.
pub fn write(package: &Package, path: &Path) -> Result<(), String> {
    let own = std::env::current_exe().map_err(|e| e.to_string())?;
    if fs::canonicalize(&own).ok().is_some_and(|own| fs::canonicalize(path).ok() == Some(own)) {
        return Err("Ese es el propio Edilpir: elige otro nombre".into());
    }
    write_from(&own, package, path)
}

fn write_from(program: &Path, package: &Package, path: &Path) -> Result<(), String> {
    let mut temporary = path.as_os_str().to_owned();
    temporary.push(".tmp");
    let run = || {
        // Conserva el permiso de ejecutarse.
        fs::copy(program, &temporary)?;
        let mut file = OpenOptions::new().append(true).open(&temporary)?;
        let bytes = to_bytes(&package.scene);
        file.write_all(&package.program)?;
        file.write_all(&bytes)?;
        file.write_all(&(package.program.len() as u64).to_le_bytes())?;
        file.write_all(&(bytes.len() as u64).to_le_bytes())?;
        file.write_all(&package.hero.unwrap_or(u32::MAX).to_le_bytes())?;
        for v in package.camera {
            file.write_all(&v.to_le_bytes())?;
        }
        file.write_all(MARK)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&temporary, path)
    };
    run().map_err(|e: std::io::Error| {
        let _ = fs::remove_file(&temporary);
        format!("{}: {e}", path.display())
    })
}

/// El juego que lleva este programa, si lleva alguno.
pub fn carried() -> Option<Result<Package, String>> {
    read(&std::env::current_exe().ok()?)
}

pub(crate) fn read(path: &Path) -> Option<Result<Package, String>> {
    let mut file = File::open(path).ok()?;
    let size = file.metadata().ok()?.len();
    let mut tail = [0; TAIL];
    file.seek(SeekFrom::Start(size.checked_sub(TAIL as u64)?)).ok()?;
    file.read_exact(&mut tail).ok()?;
    if &tail[TAIL - 16..] != MARK {
        return None;
    }
    let word = |at: usize| [tail[at], tail[at + 1], tail[at + 2], tail[at + 3]];
    let long = |at: usize| u32::from_le_bytes(word(at)) as u64 | (u32::from_le_bytes(word(at + 4)) as u64) << 32;
    let (program, length) = (long(0), long(8));
    let hero = Some(u32::from_le_bytes(word(16))).filter(|&id| id != u32::MAX);
    let camera = std::array::from_fn(|i| f32::from_le_bytes(word(20 + i * 4)));
    let mut open = || {
        let start = (length < MOST && program < MOST).then_some(size - TAIL as u64).and_then(|s| s.checked_sub(length + program));
        let start = start.ok_or("el juego está incompleto")?;
        file.seek(SeekFrom::Start(start)).map_err(|e| e.to_string())?;
        let mut code = vec![0; program as usize];
        file.read_exact(&mut code).map_err(|e| e.to_string())?;
        let mut bytes = vec![0; length as usize];
        file.read_exact(&mut bytes).map_err(|e| e.to_string())?;
        if camera.iter().any(|v: &f32| !v.is_finite()) {
            return Err("el juego está dañado".to_owned());
        }
        Ok(Package { scene: from_bytes(&bytes)?, hero, camera, program: code })
    };
    Some(open())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_game_travels_behind_its_program() {
        let folder = std::env::temp_dir().join(format!("edilpir-juego-{}", std::process::id()));
        fs::create_dir_all(&folder).unwrap();
        let (program, game) = (folder.join("programa"), folder.join("juego"));
        fs::write(&program, b"un programa cualquiera, mas largo que el final de un juego").unwrap();
        assert!(read(&program).is_none() && read(&folder.join("nada")).is_none());
        let package = Package { scene: crate::demo_scene(), hero: Some(2), camera: [1.0, 2.0, 3.0, 4.0, 5.0, 6.0], program: b"scripts".to_vec() };
        write_from(&program, &package, &game).unwrap();
        let back = read(&game).unwrap().unwrap();
        assert!(to_bytes(&back.scene) == to_bytes(&package.scene) && back.hero == Some(2) && back.camera == package.camera && back.program == package.program);
        // Roto por donde sea, da un error y no se cuelga.
        let whole = fs::read(&game).unwrap();
        assert!(whole.starts_with(&fs::read(&program).unwrap()));
        for (at, value) in [(whole.len() - TAIL, 0xFF), (whole.len() - TAIL + 6, 0xFF), (whole.len() - TAIL + 8, 0xFF), (whole.len() - TAIL + 14, 0xFF), (100, whole[100] ^ 0xFF), (whole.len() - 17, 0x7F)] {
            let mut bad = whole.clone();
            bad[at] = value;
            if at == whole.len() - 17 {
                bad[at - 1] = 0xC0;
            }
            fs::write(&game, &bad).unwrap();
            assert!(read(&game).unwrap().is_err(), "{at}");
        }
        fs::remove_dir_all(&folder).unwrap();
    }
}
