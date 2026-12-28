//! Verificador de archivos .glb según la especificación de glTF 2.0. No usa nada
//! del importador ni del exportador, salvo el lector de JSON, para que un error
//! compartido por los dos no pase inadvertido.

use crate::json::Json;

macro_rules! demand {
    ($ok:expr, $($text:tt)*) => {
        let ok: bool = $ok; // con un NaN, cualquier comparación es falsa
        if !ok {
            return Err(format!($($text)*));
        }
    };
}

type Check<T = ()> = Result<T, String>;

struct Glb<'a> {
    root: Json,
    binary: &'a [u8],
}

/// Datos de un `accessor`, ya comprobados.
struct Data {
    /// Componentes seguidos.
    values: Vec<f64>,
    width: usize,
    kind: String,
    component: usize,
    target: Option<usize>,
    /// Lleva declarados el mínimo y el máximo.
    bounded: bool,
}

impl Data {
    fn count(&self) -> usize {
        self.values.len() / self.width
    }

    fn rows(&self) -> impl Iterator<Item = &[f64]> {
        self.values.chunks(self.width)
    }
}

fn word(bytes: &[u8], at: usize) -> Check<usize> {
    let b = bytes.get(at..at + 4).ok_or("archivo cortado")?;
    Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize)
}

/// Elemento de una lista de la raíz al que se refiere `index`.
fn refer<'a>(root: &'a Json, list: &str, index: &Json) -> Check<&'a Json> {
    let i = index.index().ok_or(format!("falta una referencia a {list}"))?;
    root.get(list).list().get(i).ok_or(format!("{list}[{i}] no existe"))
}

pub fn glb(bytes: &[u8]) -> Check {
    demand!(bytes.starts_with(b"glTF"), "no empieza por glTF");
    demand!(word(bytes, 4)? == 2, "versión del contenedor");
    demand!(word(bytes, 8)? == bytes.len(), "longitud declarada");
    let json = word(bytes, 12)?;
    demand!(&bytes[16..20] == b"JSON" && json % 4 == 0, "primer trozo");
    let text = bytes.get(20..20 + json).ok_or("JSON cortado")?;
    let next = 20 + json;
    let size = word(bytes, next)?;
    demand!(&bytes[next + 4..next + 8] == b"BIN\0" && size % 4 == 0, "segundo trozo");
    demand!(next + 8 + size == bytes.len(), "sobran o faltan datos");
    let root = Json::parse(std::str::from_utf8(text).map_err(|e| e.to_string())?)?;
    let file = Glb { root, binary: &bytes[next + 8..] };
    file.structure()?;
    file.meshes()?;
    file.materials()?;
    file.nodes()?;
    file.skins()?;
    file.animations()
}

impl Glb<'_> {
    fn structure(&self) -> Check {
        let r = &self.root;
        demand!(r.get("asset").get("version").text() == Some("2.0"), "asset.version");
        let length = r.get("buffers").list()[0].get("byteLength").index();
        let length = length.ok_or("falta byteLength")?;
        demand!(length <= self.binary.len() && self.binary.len() - length < 4, "byteLength del búfer");
        for (i, v) in r.get("bufferViews").list().iter().enumerate() {
            let (start, size) = (v.get("byteOffset").index().unwrap_or(0), v.get("byteLength").index());
            let size = size.ok_or(format!("bufferViews[{i}] sin tamaño"))?;
            demand!(v.get("buffer").index() == Some(0) && size > 0, "bufferViews[{i}]");
            demand!(start + size <= length, "bufferViews[{i}] se sale del búfer");
            let target = v.get("target").index();
            demand!([None, Some(34962), Some(34963)].contains(&target), "bufferViews[{i}].target");
        }
        // Una lista presente no puede estar vacía.
        for name in ["nodes", "meshes", "materials", "accessors", "images", "textures", "animations", "skins"] {
            demand!(!r.has(name) || !r.get(name).list().is_empty(), "{name} está vacía");
        }
        (0..r.get("accessors").list().len()).try_for_each(|i| self.accessor(&i.into()).map(|_| ()))
    }

    fn accessor(&self, index: &Json) -> Check<Data> {
        let a = refer(&self.root, "accessors", index)?;
        let name = format!("accessors[{:?}]", index.index());
        let view = refer(&self.root, "bufferViews", a.get("bufferView"))?;
        let kind = a.get("type").text().unwrap_or_default().to_string();
        let width = match kind.as_str() {
            "SCALAR" => 1,
            "VEC2" => 2,
            "VEC3" => 3,
            "VEC4" => 4,
            "MAT4" => 16,
            _ => return Err(format!("{name}: tipo {kind}")),
        };
        let component = a.get("componentType").index().unwrap_or(0);
        let size = match component {
            5121 => 1,
            5123 => 2,
            5125 | 5126 => 4,
            other => return Err(format!("{name}: componente {other}")),
        };
        let count = a.get("count").index().unwrap_or(0);
        let inside = a.get("byteOffset").index().unwrap_or(0);
        let start = view.get("byteOffset").index().unwrap_or(0) + inside;
        let bytes = count * width * size;
        demand!(count > 0, "{name}: sin elementos");
        demand!(start % size == 0 && inside % size == 0, "{name}: mal alineado");
        demand!(inside + bytes <= view.get("byteLength").index().unwrap_or(0), "{name}: no cabe en su vista");
        let values: Vec<f64> = self.binary[start..start + bytes]
            .chunks(size)
            .map(|c| match component {
                5121 => c[0] as f64,
                5123 => u16::from_le_bytes([c[0], c[1]]) as f64,
                5125 => u32::from_le_bytes([c[0], c[1], c[2], c[3]]) as f64,
                _ => f32::from_le_bytes([c[0], c[1], c[2], c[3]]) as f64,
            })
            .collect();
        demand!(values.iter().all(|v| v.is_finite()), "{name}: valores no finitos");
        for (limit, pick) in [("min", f64::min as fn(f64, f64) -> f64), ("max", f64::max)] {
            let declared = a.get(limit).list();
            demand!(declared.is_empty() || declared.len() == width, "{name}.{limit}");
            for (k, d) in declared.iter().enumerate() {
                let real = values.iter().skip(k).step_by(width).copied().reduce(pick).unwrap_or(0.0);
                demand!(d.number() == Some(real as f32), "{name}.{limit}[{k}] no coincide con {real}");
            }
        }
        let bounded = a.has("min") && a.has("max");
        Ok(Data { values, width, kind, component, target: view.get("target").index(), bounded })
    }

    fn meshes(&self) -> Check {
        for mesh in self.root.get("meshes").list() {
            demand!(!mesh.get("primitives").list().is_empty(), "malla sin primitivas");
            for p in mesh.get("primitives").list() {
                let a = p.get("attributes");
                let positions = self.accessor(a.get("POSITION"))?;
                demand!(positions.kind == "VEC3" && positions.component == 5126, "POSITION");
                demand!(positions.bounded, "POSITION necesita mínimo y máximo");
                for (name, kind) in [("NORMAL", "VEC3"), ("TEXCOORD_0", "VEC2")] {
                    if !a.has(name) {
                        continue;
                    }
                    let data = self.accessor(a.get(name))?;
                    demand!(data.kind == kind && data.component == 5126, "{name}");
                    demand!(data.count() == positions.count() && data.target == Some(34962), "{name}: datos");
                    let unit = |r: &[f64]| (r.iter().map(|c| c * c).sum::<f64>().sqrt() - 1.0).abs() < 1e-3;
                    demand!(name != "NORMAL" || data.rows().all(unit), "NORMAL sin longitud 1");
                }
                demand!(a.has("JOINTS_0") == a.has("WEIGHTS_0"), "huesos y pesos van juntos");
                if a.has("JOINTS_0") {
                    let (bones, parts) = (self.accessor(a.get("JOINTS_0"))?, self.accessor(a.get("WEIGHTS_0"))?);
                    demand!(bones.kind == "VEC4" && matches!(bones.component, 5121 | 5123), "JOINTS_0");
                    demand!(parts.kind == "VEC4" && parts.component == 5126, "WEIGHTS_0");
                    let counts = [bones.count(), parts.count()];
                    demand!(counts == [positions.count(); 2], "un juego de pesos por vértice");
                    demand!([bones.target, parts.target] == [Some(34962); 2], "pesos: destino");
                    let whole = |r: &[f64]| (r.iter().sum::<f64>() - 1.0).abs() < 1e-3 && r.iter().all(|&p| p >= 0.0);
                    demand!(parts.rows().all(whole), "los pesos no suman 1");
                    let mut unused = bones.values.iter().zip(&parts.values).filter(|(_, p)| **p == 0.0);
                    demand!(unused.all(|(b, _)| *b == 0.0), "hueso sin peso distinto de 0");
                }
                if p.has("indices") {
                    let data = self.accessor(p.get("indices"))?;
                    demand!(data.kind == "SCALAR" && data.component != 5126, "índices");
                    demand!(data.target == Some(34963) && data.count().is_multiple_of(3), "índices: datos");
                    demand!(data.values.iter().all(|&i| i < positions.count() as f64), "índice fuera de la malla");
                }
                if p.has("material") {
                    let material = refer(&self.root, "materials", p.get("material"))?;
                    let pbr = material.get("pbrMetallicRoughness");
                    let mapped = pbr.has("baseColorTexture")
                        || pbr.has("metallicRoughnessTexture")
                        || material.has("normalTexture");
                    demand!(!mapped || a.has("TEXCOORD_0"), "imagen sin coordenadas UV");
                }
            }
        }
        Ok(())
    }

    fn materials(&self) -> Check {
        let r = &self.root;
        let used: Vec<&str> = r.get("extensionsUsed").list().iter().filter_map(Json::text).collect();
        for m in r.get("materials").list() {
            let pbr = m.get("pbrMetallicRoughness");
            let factors = [pbr.get("metallicFactor"), pbr.get("roughnessFactor")];
            let mut all: Vec<&Json> = pbr.get("baseColorFactor").list().iter().collect();
            all.extend(m.get("emissiveFactor").list());
            all.extend(factors.into_iter().filter(|f| f.number().is_some()));
            let valid = |f: &&Json| f.number().is_some_and(|v| (0.0..=1.0).contains(&v));
            demand!(all.iter().all(valid), "factor de material fuera de 0 a 1");
            for name in [pbr.get("baseColorTexture"), pbr.get("metallicRoughnessTexture"), m.get("normalTexture")]
            {
                if name.has("index") {
                    let texture = refer(r, "textures", name.get("index"))?;
                    refer(r, "images", texture.get("source"))?;
                }
            }
            if let Json::Object(list) = m.get("extensions") {
                for (name, _) in list {
                    demand!(used.contains(&name.as_str()), "extensión {name} sin declarar");
                }
            }
        }
        for image in r.get("images").list() {
            let view = refer(r, "bufferViews", image.get("bufferView"))?;
            demand!(!view.has("target"), "una imagen no es un atributo");
            let start = view.get("byteOffset").index().unwrap_or(0);
            let magic: &[u8] = match image.get("mimeType").text() {
                Some("image/png") => b"\x89PNG\r\n\x1a\n",
                Some("image/jpeg") => b"\xFF\xD8\xFF",
                other => return Err(format!("tipo de imagen {other:?}")),
            };
            demand!(self.binary[start..].starts_with(magic), "la imagen no es del tipo que dice");
        }
        Ok(())
    }

    fn nodes(&self) -> Check {
        let r = &self.root;
        let scene = refer(r, "scenes", r.get("scene"))?;
        let mut roots = Vec::new();
        for node in scene.get("nodes").list() {
            refer(r, "nodes", node)?;
            demand!(!roots.contains(&node.index()), "nodo repetido en la escena");
            roots.push(node.index());
        }
        // Es un árbol: cada nodo tiene un padre como mucho y los de la escena, ninguno.
        let mut parents = vec![0; r.get("nodes").list().len()];
        for child in r.get("nodes").list().iter().flat_map(|n| n.get("children").list()) {
            refer(r, "nodes", child)?;
            parents[child.index().unwrap_or(0)] += 1;
        }
        demand!(parents.iter().all(|&n| n < 2), "nodo con dos padres");
        demand!(roots.iter().all(|n| parents[n.unwrap_or(0)] == 0), "la raíz tiene padre");
        demand!(roots.len() == parents.iter().filter(|n| **n == 0).count(), "nodos fuera de la escena");
        for node in r.get("nodes").list() {
            demand!(!node.has("children") || !node.get("children").list().is_empty(), "children vacío");
            if node.has("mesh") {
                refer(r, "meshes", node.get("mesh"))?;
            }
            if let Some(q) = node.get("rotation").numbers::<4>() {
                let length: f32 = q.iter().map(|c| c * c).sum();
                demand!((length - 1.0).abs() < 1e-3, "giro sin longitud 1");
            }
        }
        Ok(())
    }

    fn skins(&self) -> Check {
        let r = &self.root;
        for skin in r.get("skins").list() {
            let joints = skin.get("joints").list();
            demand!(!joints.is_empty(), "esqueleto sin huesos");
            joints.iter().try_for_each(|j| refer(r, "nodes", j).map(|_| ()))?;
            let binds = self.accessor(skin.get("inverseBindMatrices"))?;
            demand!(binds.kind == "MAT4" && binds.component == 5126, "inverseBindMatrices");
            demand!(binds.count() == joints.len() && binds.target.is_none(), "una matriz por hueso");
            demand!(binds.rows().all(|m| [m[3], m[7], m[11], m[15]] == [0.0, 0.0, 0.0, 1.0]), "matriz no afín");
        }
        for node in r.get("nodes").list().iter().filter(|n| n.has("skin")) {
            let count = refer(r, "skins", node.get("skin"))?.get("joints").list().len();
            for p in refer(r, "meshes", node.get("mesh"))?.get("primitives").list() {
                let bones = self.accessor(p.get("attributes").get("JOINTS_0"))?;
                demand!(bones.values.iter().all(|&b| b < count as f64), "hueso que no existe");
            }
        }
        Ok(())
    }

    fn animations(&self) -> Check {
        for animation in self.root.get("animations").list() {
            demand!(!animation.get("channels").list().is_empty(), "animación sin canales");
            let mut targets = Vec::new();
            for channel in animation.get("channels").list() {
                let sampler = refer(animation, "samplers", channel.get("sampler"))?;
                let target = channel.get("target");
                refer(&self.root, "nodes", target.get("node"))?;
                let path = target.get("path").text().unwrap_or_default();
                let key = (target.get("node").index(), path.to_string());
                demand!(!targets.contains(&key), "dos canales para lo mismo: {key:?}");
                targets.push(key);
                let (input, output) =
                    (self.accessor(sampler.get("input"))?, self.accessor(sampler.get("output"))?);
                demand!(input.kind == "SCALAR" && input.component == 5126 && input.bounded, "tiempos");
                demand!(input.target.is_none() && output.target.is_none(), "la animación no es un atributo");
                let times = &input.values;
                demand!(times[0] >= 0.0 && times.windows(2).all(|t| t[0] < t[1]), "tiempos sin orden");
                let kind = match path {
                    "rotation" => "VEC4",
                    "translation" | "scale" => "VEC3",
                    other => return Err(format!("canal {other}")),
                };
                demand!(output.kind == kind && output.count() == input.count(), "valores de {path}");
                let unit = |r: &[f64]| (r.iter().map(|c| c * c).sum::<f64>() - 1.0).abs() < 1e-3;
                demand!(path != "rotation" || output.rows().all(unit), "giro sin longitud 1");
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    type Matrix = [[f64; 4]; 4]; // por columnas

    fn times(a: &Matrix, b: &Matrix) -> Matrix {
        std::array::from_fn(|c| std::array::from_fn(|r| (0..4).map(|k| a[k][r] * b[c][k]).sum()))
    }

    impl Glb<'_> {
        /// Transformación de un nodo en el mundo, con la última clave de cada
        /// animación.
        fn world(&self, node: usize) -> Matrix {
            let list = self.root.get("nodes").list();
            let animated = |path: &str| {
                let animation = &self.root.get("animations").list()[0];
                let mut all = animation.get("channels").list().iter();
                let channel = all.find(|c| {
                    let t = c.get("target");
                    t.get("node").index() == Some(node) && t.get("path").text() == Some(path)
                })?;
                let sampler = refer(animation, "samplers", channel.get("sampler")).unwrap();
                let data = self.accessor(sampler.get("output")).unwrap();
                Some(data.rows().last().unwrap().to_vec())
            };
            fn own<const N: usize>(json: &Json, or: [f32; N]) -> Vec<f64> {
                json.numbers::<N>().unwrap_or(or).iter().map(|&v| v as f64).collect()
            }
            let n = &list[node];
            let t = animated("translation").unwrap_or_else(|| own(n.get("translation"), [0.0; 3]));
            let s = animated("scale").unwrap_or_else(|| own(n.get("scale"), [1.0; 3]));
            let q = animated("rotation").unwrap_or_else(|| own(n.get("rotation"), [0.0, 0.0, 0.0, 1.0]));
            let [x, y, z, w] = [q[0], q[1], q[2], q[3]];
            let local = [
                [1.0 - 2.0 * (y * y + z * z), 2.0 * (x * y + z * w), 2.0 * (x * z - y * w), 0.0].map(|v| v * s[0]),
                [2.0 * (x * y - z * w), 1.0 - 2.0 * (x * x + z * z), 2.0 * (y * z + x * w), 0.0].map(|v| v * s[1]),
                [2.0 * (x * z + y * w), 2.0 * (y * z - x * w), 1.0 - 2.0 * (x * x + y * y), 0.0].map(|v| v * s[2]),
                [t[0], t[1], t[2], 1.0],
            ];
            let parent = list.iter().position(|p| p.get("children").list().iter().any(|c| c.index() == Some(node)));
            parent.map_or(local, |p| times(&self.world(p), &local))
        }
    }

    /// Otro programa que siga la norma debe ver la misma postura que Edilpir.
    #[test]
    fn a_skeleton_bends_the_mesh_as_the_standard_says() {
        use edilpir_math::{Vec3, vec3};
        use edilpir_scene::{Bone, Scene};
        let mut scene = Scene::default();
        let mesh = edilpir_geometry::cylinder(0.3, 2.0, 12).subdivided().subdivided();
        let o = scene.add("Brazo", std::sync::Arc::new(mesh), true);
        let bone = |parent, from: f32, to: f32| Bone::new("Hueso", parent, vec3(0.0, from, 0.0), vec3(0.0, to, 0.0));
        o.set_bones(vec![bone(None, -1.0, -0.2), bone(Some(0), -0.2, 0.4), bone(Some(1), 0.4, 1.0)]).unwrap();
        o.set_key(0);
        o.key_bones(0);
        (o.transform.position, o.transform.scale) = (vec3(3.0, 1.0, 0.0), vec3(1.0, 2.0, 1.0));
        o.set_key(10);
        o.turn_bones(&[vec3(0.2, 0.0, 0.0), vec3(0.0, 0.5, -1.0), vec3(0.3, 0.0, 0.6)], 10);
        scene.pose(3.0);
        let bytes = crate::gltf::glb(&scene).unwrap();
        assert_eq!(glb(&bytes), Ok(()));
        scene.pose(10.0);
        let json = word(&bytes, 12).unwrap();
        let root = Json::parse(std::str::from_utf8(&bytes[20..20 + json]).unwrap()).unwrap();
        let file = Glb { root, binary: &bytes[28 + json..] };
        let skin = &file.root.get("skins").list()[0];
        let binds = file.accessor(skin.get("inverseBindMatrices")).unwrap();
        let bones: Vec<Matrix> = skin
            .get("joints")
            .list()
            .iter()
            .zip(binds.rows())
            .map(|(j, b)| times(&file.world(j.index().unwrap()), &std::array::from_fn(|c| std::array::from_fn(|r| b[c * 4 + r]))))
            .collect();
        let a = file.root.get("meshes").list()[0].get("primitives").list()[0].get("attributes").clone();
        let [places, joints, parts] = ["POSITION", "JOINTS_0", "WEIGHTS_0"].map(|n| file.accessor(a.get(n)).unwrap());
        let object = &scene.objects[0];
        let wanted: Vec<Vec3> = object.mesh.positions().iter().map(|&p| object.transform.matrix().point(p)).collect();
        assert_eq!(places.count(), wanted.len());
        for ((p, j), w) in places.rows().zip(joints.rows()).zip(parts.rows()) {
            let at = |r: usize| -> f64 {
                (0..4).map(|k| {
                    let m = &bones[j[k] as usize];
                    w[k] * (m[0][r] * p[0] + m[1][r] * p[1] + m[2][r] * p[2] + m[3][r])
                }).sum()
            };
            let p = vec3(at(0) as f32, at(1) as f32, at(2) as f32);
            assert!(wanted.iter().any(|q| (*q - p).length() < 1e-4), "{p:?}");
        }
    }

    #[test]
    fn the_validator_notices_damage() {
        let good = crate::gltf::glb(&crate::tests::sample()).unwrap();
        assert_eq!(glb(&good), Ok(()));
        let text = String::from_utf8_lossy(&good).find("\"count\":").unwrap() + 8;
        let binary = 20 + word(&good, 12).unwrap() + 8;
        // Un recuento, la primera coordenada, la longitud y un dato de menos.
        for damage in [
            |b: &mut Vec<u8>, text: usize, _: usize| b[text] = b'9',
            |b: &mut Vec<u8>, _: usize, binary: usize| b[binary + 3] = 0x7F,
            |b: &mut Vec<u8>, _: usize, _: usize| b[8] ^= 4,
            |b: &mut Vec<u8>, _: usize, _: usize| _ = b.pop(),
        ] {
            let mut bad = good.clone();
            damage(&mut bad, text, binary);
            assert!(glb(&bad).is_err());
        }
    }
}
