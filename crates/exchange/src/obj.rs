//! OBJ y su archivo de materiales, MTL.

use crate::{Finish, Imported, plain_color, with_visible_uvs};
use edilpir_geometry::{Faces, Mesh, Uv};
use edilpir_math::{Vec3, vec3};
use edilpir_scene::{Pattern, Scene, Texture};
use std::collections::HashMap;
use std::fmt::Write;
use std::sync::Arc;

type Read<'a> = &'a dyn Fn(&str) -> Result<Vec<u8>, String>;

/// Caras con el mismo objeto y material.
#[derive(Default)]
struct Group {
    name: String,
    material: String,
    faces: Faces,
    corners: Vec<Uv>,
    mapped: bool,
    smooth: bool,
}

/// Admite índices negativos y polígonos, también cóncavos.
pub fn read(text: &str, name: &str, read: Read) -> Result<Imported, String> {
    let (mut positions, mut uvs): (Vec<Vec3>, Vec<Uv>) = Default::default();
    let mut groups: Vec<Group> = Vec::new();
    let mut slots: HashMap<(String, String), usize> = HashMap::new();
    let mut current: Option<usize> = None;
    let (mut object, mut material) = (name.to_string(), String::new());
    let mut smooth = false;
    let mut materials = HashMap::new();
    let mut warnings = Vec::new();
    let (mut face, mut corners): (Vec<u32>, Vec<Uv>) = Default::default();

    for (number, line) in text.lines().enumerate() {
        let fail = |what: &str| format!("OBJ, línea {}: {what}", number + 1);
        let line = line.split('#').next().unwrap_or("").trim();
        let (word, rest) = line.split_once(char::is_whitespace).unwrap_or((line, ""));
        let rest = rest.trim();
        let mut words = rest.split_ascii_whitespace();
        let mut next = || {
            let word = words.next().ok_or_else(|| fail("faltan coordenadas"))?;
            let value: f32 = word.parse().map_err(|_| fail("coordenada no válida"))?;
            if value.is_finite() { Ok(value) } else { Err(fail("coordenada no finita")) }
        };
        match word {
            "v" => positions.push(vec3(next()?, next()?, next()?)),
            "vt" => uvs.push([next()?, next().unwrap_or(0.0)]),
            "f" => {
                face.clear();
                corners.clear();
                let mut mapped = true;
                for word in words {
                    let mut parts = word.split('/');
                    // Los positivos empiezan en 1; los negativos cuentan desde el final.
                    let resolve = |index: i64, count: usize| {
                        let index = if index < 0 { count as i64 + index } else { index - 1 };
                        u32::try_from(index).ok().filter(|&i| (i as usize) < count)
                    };
                    let index = parts.next().and_then(|s| s.parse().ok());
                    let index = index.ok_or_else(|| fail("índice no válido"))?;
                    face.push(
                        resolve(index, positions.len()).ok_or_else(|| fail("índice fuera de rango"))?,
                    );
                    let uv = parts.next().and_then(|s| s.parse().ok());
                    let uv = uv.and_then(|i| resolve(i, uvs.len())).map(|i| uvs[i as usize]);
                    mapped &= uv.is_some();
                    corners.push(uv.unwrap_or_default());
                }
                if face.len() < 3 {
                    return Err(fail("una cara necesita al menos 3 vértices"));
                }
                let slot = *current.get_or_insert_with(|| {
                    *slots.entry((object.clone(), material.clone())).or_insert_with(|| {
                        groups.push(Group {
                            name: object.clone(),
                            material: material.clone(),
                            smooth,
                            ..Default::default()
                        });
                        groups.len() - 1
                    })
                });
                let group = &mut groups[slot];
                group.faces.push(&face);
                group.corners.extend(&corners);
                group.mapped |= mapped;
            }
            "o" | "g" if !rest.is_empty() => (object, current) = (rest.into(), None),
            "usemtl" => (material, current) = (rest.into(), None),
            "s" => {
                smooth = !matches!(rest, "off" | "0");
                if let Some(i) = current {
                    groups[i].smooth |= smooth;
                }
            }
            "mtllib" => match read(rest) {
                Ok(bytes) => {
                    parse_materials(&String::from_utf8_lossy(&bytes), read, &mut materials, &mut warnings);
                }
                Err(error) => warnings.push(error),
            },
            _ => {}
        }
    }

    let mut scene = Scene::default();
    for group in groups {
        // Cada objeto se queda solo con los vértices que usa.
        let mut own = HashMap::new();
        let mut kept = Vec::new();
        let mut faces = Faces::with_capacity(group.faces.len(), group.faces.corners().len());
        for f in group.faces.iter() {
            let f: Vec<u32> = f
                .iter()
                .map(|&v| {
                    *own.entry(v).or_insert_with(|| {
                        kept.push(positions[v as usize]);
                        kept.len() as u32 - 1
                    })
                })
                .collect();
            faces.push(&f);
        }
        let mesh = if group.mapped {
            Mesh::from_mapped_faces(kept, faces, &group.corners)?
        } else {
            Mesh::from_faces(kept, faces)?
        };
        let object = scene.add(&group.name, Arc::new(mesh), group.smooth);
        if let Some(finish) = materials.get(&group.material) {
            finish.apply(object);
        }
    }
    Ok(Imported { scene, warnings })
}

type Materials = HashMap<String, Finish>;

fn parse_materials(text: &str, read: Read, out: &mut Materials, warnings: &mut Vec<String>) {
    let mut images: HashMap<String, Option<Arc<Texture>>> = HashMap::new();
    let mut current = None;
    for line in text.lines() {
        let line = line.trim();
        let (word, rest) = line.split_once(char::is_whitespace).unwrap_or((line, ""));
        let rest = rest.trim();
        if word == "newmtl" {
            out.insert(rest.into(), Default::default());
            current = Some(rest.to_string());
            continue;
        }
        let Some(finish) = current.as_ref().and_then(|name| out.get_mut(name)) else { continue };
        let m = &mut finish.material;
        let numbers: Vec<f32> = rest
            .split_ascii_whitespace()
            .map_while(|w| w.parse().ok())
            .filter(|v: &f32| v.is_finite())
            .collect();
        let unit = |v: f32| v.clamp(0.0, 1.0);
        match (word, &numbers[..]) {
            // Una lámpara puede traer negro el color difuso; vale el de su luz.
            ("Kd", &[r, g, b, ..]) if m.emission == 0.0 => m.color = [r, g, b].map(unit),
            ("Ke", &[r, g, b, ..]) => {
                let top = r.max(g).max(b);
                if top > 0.0 {
                    m.emission = top;
                    m.color = [r, g, b].map(|c| unit(c / top));
                }
            }
            ("Ns", &[n, ..]) => m.roughness = 1.0 - unit(n / 1000.0).sqrt(),
            ("Pr", &[v, ..]) => m.roughness = unit(v),
            ("Pm", &[v, ..]) => m.metallic = unit(v),
            ("Ni", &[v, ..]) => m.ior = v.clamp(1.0, 4.0),
            ("d", &[v, ..]) => m.glass = 1.0 - unit(v),
            ("Tr", &[v, ..]) => m.glass = unit(v),
            ("map_Kd" | "norm" | "map_Bump" | "map_bump" | "bump" | "map_Pr" | "map_Pm", _) => {
                // El nombre puede llevar espacios; las opciones empiezan por guion.
                let mut file = rest;
                while let Some(options) = file.strip_prefix('-') {
                    if let Some(force) = options.strip_prefix("bm ") {
                        let force = force.split_ascii_whitespace().next().and_then(|w| w.parse().ok());
                        m.relief = force.filter(|f: &f32| f.is_finite()).unwrap_or(1.0);
                    }
                    let mut words = options.split_ascii_whitespace().skip(1).peekable();
                    while words.next_if(|w| w.parse::<f32>().is_ok() || matches!(*w, "on" | "off")).is_some() {}
                    match words.peek() {
                        Some(w) => file = &options[w.as_ptr() as usize - options.as_ptr() as usize..],
                        None => file = "",
                    }
                }
                let image = images.entry(file.into()).or_insert_with(|| {
                    let name = file.rsplit(['/', '\\']).next().unwrap_or(file);
                    let name = name.rsplit_once('.').map_or(name, |(n, _)| n);
                    let image = read(file)
                        .and_then(|bytes| Texture::new(name, bytes).map_err(|e| format!("{file}: {e}")));
                    image.map(Arc::new).map_err(|e| warnings.push(e)).ok()
                });
                let Some(image) = image.clone() else { continue };
                match word {
                    "map_Kd" => {
                        (m.pattern, finish.texture) = (Pattern::Image, Some(image));
                        if m.color == [0.0; 3] {
                            m.color = [1.0; 3];
                        }
                    }
                    "map_Pr" => finish.maps.roughness = Some(image),
                    "map_Pm" => finish.maps.metallic = Some(image),
                    _ => finish.maps.relief = Some(image.as_relief()),
                }
            }
            _ => {}
        }
    }
}

/// El OBJ, su MTL y las imágenes, con sus nombres. `taken` indica si un nombre
/// ya lo usa otra imagen.
pub fn files(
    scene: &Scene,
    name: &str,
    taken: &dyn Fn(&str, &[u8]) -> bool,
) -> Vec<(String, Vec<u8>)> {
    let mut files: Vec<(String, Vec<u8>)> = Vec::new();
    let mut images: HashMap<*const Texture, String> = HashMap::new();
    let mut obj = format!("# Edilpir\nmtllib {name}.mtl\n");
    let mut mtl = String::from("# Edilpir\n");
    let (mut first, mut first_uv) = (1, 1);
    for (number, o) in scene.objects.iter().enumerate() {
        let mesh = with_visible_uvs(o);
        let matrix = o.transform.matrix();
        let mirrored = matrix.determinant() < 0.0;
        let label = o.name.replace(['\n', '\r', '#'], "_");
        _ = writeln!(obj, "o {label}");
        for &p in mesh.positions() {
            let p = matrix.point(p);
            _ = writeln!(obj, "v {} {} {}", p.x, p.y, p.z);
        }
        let uvs = mesh.corner_uvs();
        uvs.iter().for_each(|[u, v]| _ = writeln!(obj, "vt {u} {v}"));
        _ = writeln!(obj, "usemtl m{number}\ns {}", if o.smooth { "1" } else { "off" });
        let mut corner = 0;
        let mut write_face = |face: &[u32]| {
            obj.push('f');
            for k in 0..face.len() {
                let k = if mirrored { face.len() - 1 - k } else { k };
                _ = write!(obj, " {}", first + face[k] as usize);
                if !uvs.is_empty() {
                    _ = write!(obj, "/{}", first_uv + corner + k);
                }
            }
            obj.push('\n');
            corner += face.len();
        };
        match mesh.polygons() {
            Some(faces) => faces.iter().for_each(&mut write_face),
            None => mesh.triangles().iter().for_each(|t| write_face(t)),
        }
        first += mesh.positions().len();
        first_uv += uvs.len();

        let m = &o.material;
        let color = plain_color(o);
        _ = writeln!(mtl, "\nnewmtl m{number}\nKd {} {} {}", color[0], color[1], color[2]);
        if m.emission > 0.0 {
            let [r, g, b] = color.map(|c| c * m.emission);
            _ = writeln!(mtl, "Ke {r} {g} {b}");
        }
        _ = writeln!(mtl, "Ns {}", (1.0 - m.roughness).powi(2) * 1000.0);
        _ = writeln!(mtl, "Pr {}\nPm {}\nNi {}\nd {}", m.roughness, m.metallic, m.ior, 1.0 - m.glass);
        let color = o.texture.as_ref().filter(|_| m.pattern == Pattern::Image);
        let [relief, roughness, metallic] = o.maps.all().map(Option::as_ref);
        let bump = format!("norm -bm {}", m.relief);
        for (word, t) in [("map_Kd", color), (&bump, relief), ("map_Pr", roughness), ("map_Pm", metallic)] {
            let Some(t) = t else { continue };
            let file = images.entry(Arc::as_ptr(t)).or_insert_with(|| {
                let (bytes, kind) = t.picture();
                let mut named = (1..).map(|n| format!("{name}_{n}.{kind}"));
                let free = |f: &String| !taken(f, &bytes) && files.iter().all(|(used, _)| used != f);
                let file = named.find(free).unwrap_or_default();
                files.push((file.clone(), bytes.into_owned()));
                file
            });
            _ = writeln!(mtl, "{word} {file}");
        }
    }
    files.push((format!("{name}.mtl"), mtl.into_bytes()));
    files.push((format!("{name}.obj"), obj.into_bytes()));
    files
}

#[cfg(test)]
mod tests {
    use super::*;

    fn nothing(_: &str) -> Result<Vec<u8>, String> {
        Err("no está".into())
    }

    #[test]
    fn quads_slashes_and_negative_indices() {
        let text = "# plano\nv 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nvn 0 0 1\nf 1//1 2//1 3//1 4//1\nf -4 -3 -2\n";
        let scene = read(text, "plano", &nothing).unwrap().scene;
        let mesh = &scene.objects[0].mesh;
        assert_eq!((scene.objects.len(), scene.objects[0].name.as_str()), (1, "plano"));
        assert_eq!(mesh.positions().len(), 4);
        assert_eq!((mesh.face_count(), mesh.triangles().len()), (2, 3));
        assert_eq!(mesh.triangles()[2], [0, 1, 2]);
        assert!(mesh.uvs().is_none());
    }

    #[test]
    fn malformed_input_is_an_error() {
        for bad in ["v 1 2", "v 1 2 x", "v nan 0 0", "v 0 0 0\nf 1 1", "f 1 2 3", "f 0 0 0", "f -1 -2 -3"] {
            assert!(read(bad, "x", &nothing).is_err(), "{bad:?} debería fallar");
        }
    }

    #[test]
    fn objects_materials_and_options() {
        let png = edilpir_scene::stored_png(1, 1, &[0, 255, 0, 0]);
        let mtl = "newmtl rojo mate\nKd 1 0 0\nNs 250\nnewmtl foto\nKd 0 0 0\nmap_Kd -s 1 1 1 -clamp on dir\\mi foto.png\n\
                   newmtl luz\nKe 8 4 0\nKd 0 0 0\nmap_Kd perdida.png\n";
        let files = |name: &str| match name {
            "mis cosas.mtl" => Ok(mtl.as_bytes().to_vec()),
            "dir\\mi foto.png" => Ok(png.clone()),
            _ => Err(format!("{name}: no está")),
        };
        let text = "mtllib mis cosas.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nv 0 0 1\nvt 0 0\nvt 1 0\nvt 0 1\n\
                    o A\ns 1\nusemtl rojo mate\nf 1 2 3\nusemtl foto\nf 1/1 2/2 4/3\n\
                    usemtl rojo mate\nf 2 3 4\no B\nusemtl luz\nf 1 3 4\n";
        let Imported { scene, warnings } = read(text, "x", &files).unwrap();
        assert_eq!(warnings, ["perdida.png: no está"]);
        let [red, photo, light] = &scene.objects[..] else { panic!("{}", scene.objects.len()) };
        assert_eq!((red.mesh.face_count(), red.material.color, red.smooth), (2, [1.0, 0.0, 0.0], true));
        assert!((red.material.roughness - 0.5).abs() < 1e-6 && !red.material.mapped);
        assert_eq!((photo.material.color, photo.material.mapped), ([1.0; 3], true));
        assert_eq!(photo.mesh.uvs().unwrap()[0], [[0.0, 0.0], [1.0, 0.0], [0.0, 1.0]]);
        assert_eq!(photo.texture.as_ref().unwrap().name, "mi foto");
        assert_eq!((light.material.emission, light.material.color), (8.0, [1.0, 0.5, 0.0]));
        assert_eq!(light.mesh.positions().len(), 3);
    }
}
