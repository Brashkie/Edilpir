//! Intercambio con otros programas: OBJ con materiales y glTF.

mod gltf;
mod json;
mod obj;
mod skin;
#[cfg(test)]
mod validate;

use edilpir_geometry::{EditMesh, Mesh, Unwrap};
use edilpir_math::Vec3;
use edilpir_scene::{Maps, Material, Object, Pattern, Scene, Texture};
use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;

/// Lo leído y lo que no se ha podido leer sin que impida usar el resto.
#[derive(Debug)]
pub struct Imported {
    pub scene: Scene,
    pub warnings: Vec<String>,
}

/// Material leído, con sus imágenes.
#[derive(Clone, Default)]
struct Finish {
    material: Material,
    texture: Option<Arc<Texture>>,
    maps: Maps,
}

impl Finish {
    fn apply(&self, object: &mut Object) {
        object.material = self.material;
        object.material.mapped = object.mesh.uvs().is_some();
        (object.texture, object.maps) = (self.texture.clone(), self.maps.clone());
    }
}

fn extension(path: &Path) -> String {
    path.extension().unwrap_or_default().to_string_lossy().to_lowercase()
}

pub fn import(path: &Path) -> Result<Imported, String> {
    let fail = |e: String| format!("{}: {e}", path.display());
    let bytes = std::fs::read(path).map_err(|e| fail(e.to_string()))?;
    let folder = path.parent().unwrap_or(Path::new(""));
    let name = path.file_stem().unwrap_or_default().to_string_lossy();
    // Rutas de otro sistema pueden traer barras invertidas.
    let read = |file: &str| {
        let file = folder.join(file.replace('\\', "/"));
        std::fs::read(&file).map_err(|e| format!("{}: {e}", file.display()))
    };
    let result = match extension(path).as_str() {
        "gltf" | "glb" => gltf::read(&bytes, &name, &read),
        "obj" => obj::read(&String::from_utf8_lossy(&bytes), &name, &read),
        _ => Err("tipo de archivo desconocido".into()),
    };
    let imported = result.map_err(fail)?;
    if imported.scene.objects.is_empty() {
        return Err(fail("no contiene caras".into()));
    }
    Ok(imported)
}

/// Escribe la escena con el formato de la extensión.
pub fn export(scene: &Scene, path: &Path) -> Result<(), String> {
    let write = |path: &Path, bytes: &[u8]| {
        std::fs::write(path, bytes).map_err(|e| format!("{}: {e}", path.display()))
    };
    if scene.objects.is_empty() {
        return Err("No hay nada que exportar".into());
    }
    match extension(path).as_str() {
        "glb" => write(path, &gltf::glb(scene)?),
        "obj" => {
            let name = path.file_stem().unwrap_or_default().to_string_lossy();
            // Una imagen no debe sustituir a otra que ya hubiera en la carpeta.
            let taken = |file: &str, bytes: &[u8]| {
                let path = path.with_file_name(file);
                path.exists() && std::fs::read(path).is_ok_and(|old| old != bytes)
            };
            for (file, bytes) in obj::files(scene, &name, &taken) {
                write(&path.with_file_name(file), &bytes)?;
            }
            Ok(())
        }
        _ => Err("solo se exporta a .glb y .obj".into()),
    }
}

/// Malla de un objeto con las UV que muestran la imagen como en Edilpir. Otros
/// programas no conocen la proyección en caja, así que se convierte en UV.
fn with_visible_uvs(object: &Object) -> Arc<Mesh> {
    let m = &object.material;
    let own = m.mapped && object.mesh.uvs().is_some();
    let shown = m.pattern == Pattern::Image && object.texture.is_some();
    if (!shown && object.maps.is_empty()) || (own && m.pattern_scale == 1.0) {
        return object.mesh.clone();
    }
    let mut mesh = EditMesh::from(&*object.mesh);
    if !own {
        let all: Vec<usize> = (0..mesh.faces.len()).collect();
        mesh.unwrap(&all, Unwrap::Box);
    }
    let center = if own { 0.0 } else { 0.5 };
    mesh.uvs.iter_mut().flatten().for_each(|c| *c = (*c - center) * m.pattern_scale + center);
    mesh.to_mesh().map_or_else(|_| object.mesh.clone(), Arc::new)
}

/// Color sin dibujo: con imagen, el que la multiplica; con cuadros o ruido, que
/// otros programas no tienen, el medio.
fn plain_color(object: &Object) -> [f32; 3] {
    match object.material.pattern {
        Pattern::Image if object.texture.is_some() => object.material.color,
        _ => object.average_color(),
    }
}

/// Une los vértices que están en el mismo sitio. Muchos formatos los repiten en
/// cada esquina, y así la malla no se podría modelar.
#[derive(Default)]
struct Welder {
    positions: Vec<Vec3>,
    known: HashMap<[u32; 3], u32>,
}

impl Welder {
    fn add(&mut self, p: Vec3) -> u32 {
        let key = p.to_array().map(|c| (c + 0.0).to_bits());
        *self.known.entry(key).or_insert_with(|| {
            self.positions.push(p);
            self.positions.len() as u32 - 1
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_scene::Shared;
    use edilpir_geometry::{cube, plane, sphere};
    use edilpir_math::vec3;
    use edilpir_scene::{Texture, stored_png};

    pub(crate) fn sample() -> Scene {
        let mut scene = Scene::default();
        let raw = [0, 255, 0, 0, 0, 255, 0, 0, 0, 0, 255, 255, 255, 255];
        let image = Arc::new(Texture::new("mi foto", stored_png(2, 2, &raw)).unwrap());
        let o = scene.add("Caja \"ñ\" 1", Arc::new(cube(1.0)), false);
        o.transform.position = vec3(1.0, 2.0, -3.0);
        o.transform.rotation = vec3(0.4, -0.7, 1.1);
        o.transform.scale = vec3(1.0, 2.0, 0.5);
        o.material.color = [1.0, 0.5, 0.25];
        o.material.pattern = Pattern::Image;
        o.material.pattern_scale = 2.0;
        o.texture = Some(image);
        let o = scene.add("Bola", Arc::new(sphere(1.0, 16, 8)), true);
        o.transform.scale.x = -1.0;
        (o.material.metallic, o.material.roughness) = (1.0, 0.25);
        let o = scene.add("Lámpara", Arc::new(plane(1.0)), false);
        (o.material.emission, o.material.color) = (12.0, [1.0, 0.8, 0.5]);
        let o = scene.add("Cristal", Arc::new(cube(0.5)), false);
        (o.material.glass, o.material.ior) = (1.0, 1.33);
        let map = |color: u32| {
            let file = edilpir_scene::encode_png(2, 1, &[color, color ^ 0x101010]);
            Some(Arc::new(Texture::new("mapa", file).unwrap()))
        };
        let normals = map(0xA060E0);
        for o in &mut scene.objects[..2] {
            let o = Shared::make_mut(o);
            o.maps = Maps { relief: normals.clone(), roughness: map(0x804020), metallic: map(0x3050F0) };
            o.material.relief = 0.5;
        }
        // Una vuelta y media, con un objeto que además se desplaza y cambia de tamaño.
        let o = Shared::make_mut(&mut scene.objects[0]);
        o.set_key(6);
        o.transform.rotation.y += 9.0;
        o.transform.position.x = 4.0;
        o.transform.scale.z = 1.5;
        o.set_key(30);
        scene.pose(0.0);
        scene
    }

    fn volume(o: &Object) -> f32 {
        let m = o.transform.matrix();
        let p = |v: u32| m.point(o.mesh.positions()[v as usize]);
        let sum: f32 =
            o.mesh.triangles().iter().map(|t| p(t[0]).dot(p(t[1]).cross(p(t[2]))) / 6.0).sum();
        // Un reflejo da la vuelta a las caras, y al dibujar se tiene en cuenta.
        sum * m.determinant().signum()
    }

    #[test]
    fn everything_survives_a_round_trip() {
        let folder = std::env::temp_dir().join(format!("edilpir-intercambio-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let scene = sample();
        for file in ["escena.glb", "mi escena.obj"] {
            let path = folder.join(file);
            export(&scene, &path).unwrap();
            let back = import(&path).unwrap();
            assert!(back.warnings.is_empty(), "{:?}", back.warnings);
            assert_eq!(back.scene.objects.len(), 4, "{file}");
            for (a, b) in scene.objects.iter().zip(&back.scene.objects) {
                assert_eq!(a.smooth, b.smooth, "{file} {}", a.name);
                assert_eq!(a.mesh.positions().len(), b.mesh.positions().len(), "{file} {}", a.name);
                assert_eq!(a.mesh.triangles().len(), b.mesh.triangles().len());
                let bounds = |o: &Shared| Scene::bounds([o]).unwrap();
                let ((al, ah), (bl, bh)) = (bounds(a), bounds(b));
                // La caja de un objeto girado depende de sus ejes; basta el centro.
                assert!(((al + ah) - (bl + bh)).length() < 1e-3, "{file} {}", a.name);
                assert!((volume(a) - volume(b)).abs() < 1e-3, "{file} {}: {} {}", a.name, volume(a), volume(b));
                let (m, n) = (&a.material, &b.material);
                let close = |x: f32, y: f32| (x - y).abs() < 2e-3;
                assert!((0..3).all(|i| close(m.color[i], n.color[i])), "{file} {:?} {:?}", m.color, n.color);
                assert!(close(m.metallic, n.metallic) && close(m.roughness, n.roughness));
                assert!((m.emission - n.emission).abs() < 0.01 && close(m.glass, n.glass) && close(m.ior, n.ior));
            }
            for (a, b) in scene.objects[..2].iter().zip(&back.scene.objects) {
                assert!((a.material.relief - b.material.relief).abs() < 1e-3);
                let pixel = |m: &Option<Arc<Texture>>, i: usize| m.as_ref().unwrap().levels[0].2[0].to_le_bytes()[i];
                assert_eq!(pixel(&a.maps.relief, 0), pixel(&b.maps.relief, 0));
                assert_eq!(pixel(&a.maps.roughness, 1), pixel(&b.maps.roughness, 1));
                assert_eq!(pixel(&a.maps.metallic, 2), pixel(&b.maps.metallic, 2));
            }
            if file.ends_with("glb") {
                let mut at = back.scene.clone();
                assert_eq!((back.scene.timeline.fps, back.scene.timeline.end), (24, 30));
                for frame in 0..=35 {
                    let frame = frame as f32;
                    at.pose(frame);
                    let mut wanted = scene.clone();
                    wanted.pose(frame);
                    let [m, n] = [&at, &wanted].map(|s| s.objects[0].transform.matrix());
                    let error = (m.x - n.x).length() + (m.y - n.y).length() + (m.z - n.z).length() + (m.t - n.t).length();
                    assert!(error < 2e-3, "{frame}: {error}");
                }
            }
            let (a, b) = (&scene.objects[0], &back.scene.objects[0]);
            assert_eq!(b.texture.as_ref().unwrap().file, a.texture.as_ref().unwrap().file);
            assert!(b.material.mapped && b.material.pattern == Pattern::Image);
            // Cada cara lleva dos repeticiones por lado: 4 imágenes, 6 caras, 2 por área doble.
            let area: f32 = b.mesh.uvs().unwrap().iter()
                .map(|[a, b, c]| (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]))
                .sum();
            assert!((area - 48.0).abs() < 1e-2, "{file}: {area}");
        }
        // OBJ conserva los polígonos.
        assert_eq!(import(&folder.join("mi escena.obj")).unwrap().scene.objects[0].mesh.face_count(), 6);
        std::fs::remove_dir_all(&folder).unwrap();
        assert!(export(&Scene::default(), &folder.join("x.glb")).is_err());
        assert!(import(&folder.join("no.glb")).is_err());
    }
}
