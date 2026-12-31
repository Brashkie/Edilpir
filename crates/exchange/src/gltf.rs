//! glTF 2.0: lee `.gltf` y `.glb`, y escribe `.glb`.

use crate::json::Json;
use crate::skin::{Influence, Rig, Stage, rig};
use crate::{Finish, Imported, plain_color, with_visible_uvs};
use edilpir_geometry::{Mesh, Uv};
use edilpir_kernels::geometry::unique;
use edilpir_math::{Affine, Vec3, nearest_turn, vec3};
use edilpir_scene::{Bone, Ease, Maps, Material, Motion, Object, Pattern, Scene, Shared, Texture, Transform, Weight};
use std::collections::HashMap;
use std::sync::Arc;

type Read<'a> = &'a dyn Fn(&str) -> Result<Vec<u8>, String>;

const MAGIC: u32 = 0x4654_6C67;
const JSON: u32 = 0x4E4F_534A;
const BIN: u32 = 0x004E_4942;
pub(crate) const CUT: &str = "glTF incompleto o dañado";

/// Extensiones sin las que el modelo no se entendería y que sí se leen.
const KNOWN: [&str; 5] = [
    "KHR_materials_transmission",
    "KHR_materials_ior",
    "KHR_materials_emissive_strength",
    "KHR_texture_transform",
    "KHR_materials_unlit",
];

// ------------------------------------------------------------------ lectura

pub fn read(data: &[u8], name: &str, read: Read) -> Result<Imported, String> {
    let (text, binary) = if data.starts_with(&MAGIC.to_le_bytes()) {
        split_glb(data)?
    } else {
        (data, None)
    };
    let text = std::str::from_utf8(text).map_err(|_| "el JSON no es UTF-8")?;
    let root = Json::parse(text.trim_start_matches('\u{feff}'))?;
    if root.get("asset").get("version").text().is_none_or(|v| !v.starts_with("2.")) {
        return Err("solo se lee glTF 2".into());
    }
    let required = root.get("extensionsRequired").list().iter().filter_map(Json::text);
    if let Some(extra) = required.into_iter().find(|e| !KNOWN.contains(e)) {
        return Err(format!("usa la extensión {extra}, que no se puede leer"));
    }
    let mut buffers = Vec::new();
    for (i, buffer) in root.get("buffers").list().iter().enumerate() {
        buffers.push(match buffer.get("uri").text() {
            Some(uri) => fetch(uri, read)?,
            None if i == 0 => binary.ok_or(CUT)?.to_vec(),
            None => return Err(CUT.into()),
        });
    }
    let mut file = File { root: &root, buffers, warnings: Vec::new() };
    let materials = file.materials(read);

    let mut scene = Scene::default();
    let nodes = root.get("nodes").list();
    let start = root.get("scene").index().unwrap_or(0);
    let roots = root.get("scenes").list().get(start).map(|s| s.get("nodes").list().to_vec());
    let roots = roots.unwrap_or_else(|| (0..nodes.len()).map(Json::from).collect());
    // Cada nodo tiene un solo padre: visitarlo dos veces sería un ciclo.
    let mut visited = vec![false; nodes.len()];
    let mut pending: Vec<(usize, Affine)> =
        roots.iter().rev().filter_map(Json::index).map(|n| (n, Affine::IDENTITY)).collect();
    let mut parents: Vec<Option<usize>> = vec![None; nodes.len()];
    // Objetos sin deformar y el nodo del que salen.
    let mut placed: Vec<(usize, usize)> = Vec::new();
    let mut meshes: HashMap<(usize, usize), Shape> = HashMap::new();
    let mut skinned: Vec<Skinned> = Vec::new();
    while let Some((index, parent)) = pending.pop() {
        let node = nodes.get(index).ok_or(CUT)?;
        if std::mem::replace(&mut visited[index], true) {
            continue;
        }
        let world = then(&parent, &local(node));
        for child in node.get("children").list().iter().filter_map(Json::index) {
            if let Some(parent) = parents.get_mut(child).filter(|p| p.is_none()) {
                *parent = Some(index);
            }
        }
        pending.extend(node.get("children").list().iter().rev().filter_map(Json::index).map(|n| (n, world)));
        let Some(number) = node.get("mesh").index() else { continue };
        let mesh = root.get("meshes").list().get(number).ok_or(CUT)?;
        let title = node.get("name").text().or(mesh.get("name").text()).unwrap_or(name);
        for (part, primitive) in mesh.get("primitives").list().iter().enumerate() {
            let Shape { mesh: shape, smooth, influences } = match meshes.get(&(number, part)) {
                Some(known) => known.clone(),
                None => {
                    let Some(shape) = file.primitive(primitive)? else { continue };
                    meshes.insert((number, part), shape.clone());
                    shape
                }
            };
            if decompose(&world).is_some() {
                placed.push((scene.objects.len(), index));
            }
            if let (Some(skin), Some(influences)) = (node.get("skin").index(), influences) {
                skinned.push(Skinned { object: scene.objects.len(), skin, mesh: shape.clone(), influences });
            }
            let (transform, shape) = place(&world, shape)?;
            let object = scene.add(title, shape, smooth);
            object.transform = transform;
            if let Some(finish) = primitive.get("material").index().and_then(|i| materials.get(i)) {
                finish.apply(object);
            }
        }
    }
    let channels = file.channels();
    let locals = nodes.iter().map(Local::read).collect();
    let stage = Stage { nodes: locals, json: nodes, parents: &parents, channels: &channels, fps: frame_rate(&channels) };
    let mut end = dress(&mut scene, &mut file, &stage, &skinned, &mut placed);
    end = end.max(animate(&mut scene, &stage, &placed));
    if end > 0 {
        (scene.timeline.fps, scene.timeline.end) = (stage.fps, end);
        scene.pose(0.0);
    }
    Ok(Imported { scene, warnings: file.warnings })
}

/// Una malla del archivo y, si los tiene, los huesos de cada vértice.
#[derive(Clone)]
struct Shape {
    mesh: Arc<Mesh>,
    smooth: bool,
    influences: Option<Arc<Vec<Influence>>>,
}

/// Objeto que va donde lo llevan los huesos.
struct Skinned {
    object: usize,
    skin: usize,
    mesh: Arc<Mesh>,
    influences: Arc<Vec<Influence>>,
}

/// Pone sus esqueletos a los objetos. Devuelve el último fotograma con clave. Los que
/// no se pueden leer se quedan como los demás, y se avisa.
fn dress(
    scene: &mut Scene,
    file: &mut File,
    stage: &Stage,
    skinned: &[Skinned],
    placed: &mut Vec<(usize, usize)>,
) -> u32 {
    let mut rigs: HashMap<usize, Result<Rig, String>> = HashMap::new();
    let mut end = 0;
    for s in skinned {
        let known = rigs.entry(s.skin).or_insert_with(|| {
            let skin = file.root.get("skins").list().get(s.skin).ok_or(CUT)?;
            rig(file, stage, skin)
        });
        let object = Shared::make_mut(&mut scene.objects[s.object]);
        let done = known.clone().and_then(|rig| {
            object.set_base(s.mesh.clone())?;
            rig.apply(object, &s.influences)?;
            Ok(rig)
        });
        let warning = match done {
            Ok(rig) => {
                placed.retain(|(o, _)| *o != s.object);
                end = end.max(rig.end);
                rig.loose.then(|| {
                    format!("{}: hay huesos que se desplazan o cambian de tamaño, y aquí solo giran", object.name)
                })
            }
            Err(error) => Some(format!("{}: esqueleto no leído: {error}", object.name)),
        };
        file.warnings.extend(warning.filter(|w| !file.warnings.contains(w)));
    }
    end
}

fn split_glb(data: &[u8]) -> Result<(&[u8], Option<&[u8]>), String> {
    let word = |at: usize| {
        let bytes = data.get(at..at + 4).ok_or(CUT)?;
        Ok::<_, String>(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    };
    let (mut text, mut binary) = (None, None);
    let mut at = 12;
    while at < data.len() {
        let (length, kind) = (word(at)? as usize, word(at + 4)?);
        let body = data.get(at + 8..at + 8 + length).ok_or(CUT)?;
        match kind {
            JSON => text = Some(body),
            BIN => binary = Some(body),
            _ => {}
        }
        at += 8 + length.next_multiple_of(4);
    }
    Ok((text.ok_or(CUT)?, binary))
}

/// Contenido de un archivo vecino o incrustado en la propia dirección.
fn fetch(uri: &str, read: Read) -> Result<Vec<u8>, String> {
    if let Some(data) = uri.strip_prefix("data:") {
        let (_, body) = data.split_once(";base64,").ok_or(CUT)?;
        return base64(body).ok_or(CUT.into());
    }
    // Los espacios y las letras con tilde vienen como %20.
    let bytes = uri.as_bytes();
    let (mut name, mut i) = (Vec::new(), 0);
    while i < bytes.len() {
        let code = uri.get(i + 1..i + 3).filter(|_| bytes[i] == b'%');
        match code.and_then(|c| u8::from_str_radix(c, 16).ok()) {
            Some(byte) => (name.push(byte), i += 3).0,
            None => (name.push(bytes[i]), i += 1).0,
        }
    }
    read(&String::from_utf8_lossy(&name))
}

fn base64(text: &str) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(text.len() / 4 * 3);
    let (mut bits, mut count) = (0u32, 0);
    for byte in text.trim_end_matches('=').bytes() {
        let value = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a' + 26,
            b'0'..=b'9' => byte - b'0' + 52,
            b'+' | b'-' => 62,
            b'/' | b'_' => 63,
            b'\r' | b'\n' => continue,
            _ => return None,
        };
        bits = bits << 6 | value as u32;
        count += 6;
        if count >= 8 {
            count -= 8;
            out.push((bits >> count) as u8);
        }
    }
    Some(out)
}

/// `inner` seguida de `outer`.
pub(crate) fn then(outer: &Affine, inner: &Affine) -> Affine {
    let turn = |v: Vec3| outer.point(v) - outer.t;
    Affine { x: turn(inner.x), y: turn(inner.y), z: turn(inner.z), t: outer.point(inner.t) }
}

/// Un nodo respecto al que lo contiene.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Local {
    /// Si la hay, lo demás no cuenta.
    matrix: Option<Affine>,
    translation: Vec3,
    rotation: [f32; 4],
    scale: Vec3,
}

impl Local {
    pub fn read(node: &Json) -> Local {
        let matrix = node.get("matrix").numbers::<16>().map(|m| {
            let column = |i: usize| vec3(m[i * 4], m[i * 4 + 1], m[i * 4 + 2]);
            Affine { x: column(0), y: column(1), z: column(2), t: column(3) }
        });
        let vector = |name: &str, default: Vec3| node.get(name).numbers().map_or(default, Vec3::from_array);
        Local {
            matrix,
            translation: vector("translation", Vec3::ZERO),
            rotation: node.get("rotation").numbers().unwrap_or([0.0, 0.0, 0.0, 1.0]),
            scale: vector("scale", Vec3::ONE),
        }
    }

    pub fn set(&mut self, path: &str, value: [f32; 4]) {
        let v = vec3(value[0], value[1], value[2]);
        match path {
            "rotation" => self.rotation = value,
            "translation" => self.translation = v,
            _ => self.scale = v,
        }
    }

    pub fn matrix(&self) -> Affine {
        if let Some(m) = self.matrix {
            return m;
        }
        let ([x, y, z, w], scale) = (self.rotation, self.scale);
        let s = 2.0 / (x * x + y * y + z * z + w * w).max(1e-20);
        Affine {
            x: vec3(1.0 - s * (y * y + z * z), s * (x * y + w * z), s * (x * z - w * y)) * scale.x,
            y: vec3(s * (x * y - w * z), 1.0 - s * (x * x + z * z), s * (y * z + w * x)) * scale.y,
            z: vec3(s * (x * z + w * y), s * (y * z - w * x), 1.0 - s * (x * x + y * y)) * scale.z,
            t: self.translation,
        }
    }
}

fn local(node: &Json) -> Affine {
    Local::read(node).matrix()
}

/// Posición, giro y escala equivalentes; `None` si los ejes no son perpendiculares.
pub(crate) fn decompose(world: &Affine) -> Option<Transform> {
    let mut scale = vec3(world.x.length(), world.y.length(), world.z.length());
    if world.determinant() < 0.0 {
        scale.x = -scale.x;
    }
    let turn = Affine {
        x: world.x * (1.0 / scale.x),
        y: world.y * (1.0 / scale.y),
        z: world.z * (1.0 / scale.z),
        t: Vec3::ZERO,
    };
    let skew = turn.x.dot(turn.y).abs() + turn.y.dot(turn.z).abs() + turn.z.dot(turn.x).abs();
    (skew < 1e-3).then(|| Transform { position: world.t, rotation: turn.euler(), scale })
}

/// Coloca un objeto. Lo que no se puede expresar como giro y escala pasa a la malla.
fn place(world: &Affine, mesh: Arc<Mesh>) -> Result<(Transform, Arc<Mesh>), String> {
    if let Some(transform) = decompose(world) {
        return Ok((transform, mesh));
    }
    let positions = mesh.positions().iter().map(|&p| world.point(p)).collect();
    let flip = |t: &[u32; 3]| if world.determinant() < 0.0 { [t[0], t[2], t[1]] } else { *t };
    let baked = Mesh::new(positions, mesh.triangles().iter().map(flip).collect())?;
    let baked = match mesh.uvs() {
        Some(uvs) => baked.with_uvs(
            uvs.iter().map(|&[a, b, c]| if world.determinant() < 0.0 { [a, c, b] } else { [a, b, c] }).collect(),
        )?,
        None => baked,
    };
    Ok((Transform::default(), Arc::new(baked)))
}

/// Valores de una propiedad de un nodo a lo largo del tiempo.
pub(crate) struct Channel {
    pub node: usize,
    /// `translation`, `rotation` o `scale`.
    pub path: String,
    pub times: Vec<f32>,
    pub values: Vec<[f32; 4]>,
    pub hold: bool,
}

impl Channel {
    pub fn at(&self, time: f32) -> [f32; 4] {
        let next = self.times.partition_point(|&t| t <= time);
        let (a, b) = (next.saturating_sub(1), next.min(self.times.len() - 1));
        let (from, mut to) = (self.values[a], self.values[b]);
        let span = self.times[b] - self.times[a];
        if self.hold || span <= 0.0 {
            return from;
        }
        let t = ((time - self.times[a]) / span).clamp(0.0, 1.0);
        let (mut p, mut q) = (1.0 - t, t);
        if self.path == "rotation" {
            let mut cosine: f32 = (0..4).map(|i| from[i] * to[i]).sum();
            if cosine < 0.0 {
                (cosine, to) = (-cosine, to.map(|c| -c));
            }
            // A velocidad constante; con ángulos mínimos da igual.
            if cosine < 0.9995 {
                let angle = cosine.acos();
                (p, q) = (((1.0 - t) * angle).sin() / angle.sin(), (t * angle).sin() / angle.sin());
            }
        }
        [0, 1, 2, 3].map(|i| from[i] * p + to[i] * q)
    }
}

/// Fotogramas por segundo con los que todas las claves caen en uno.
fn frame_rate(channels: &[Channel]) -> u32 {
    let whole = |fps: &&u32| {
        let exact = |t: &f32| (t * **fps as f32 - (t * **fps as f32).round()).abs() < 0.02;
        channels.iter().all(|c| c.times.iter().all(exact))
    };
    *[24, 25, 30, 60].iter().find(whole).unwrap_or(&30)
}

/// Lleva la animación de los nodos a claves en el mundo, una por fotograma, y
/// quita las que sobran. Devuelve el último fotograma con clave.
fn animate(scene: &mut Scene, stage: &Stage, placed: &[(usize, usize)]) -> u32 {
    let mut end = 0;
    for &(object, node) in placed {
        let chain = stage.chain(node);
        let Some((lo, hi)) = stage.span(|n| chain.contains(&n)) else { continue };
        let mut poses: Vec<[f32; 9]> = Vec::new();
        for f in lo..=hi {
            let Some(mut pose) = decompose(&stage.world(&chain, Some(f))) else { break };
            if let Some(last) = poses.last() {
                pose.rotation = nearest_turn(pose.rotation, vec3(last[3], last[4], last[5]));
            }
            poses.push(pose.to_values());
        }
        if poses.len() != (hi - lo + 1) as usize || poses.as_flattened().iter().any(|v| !v.is_finite()) {
            continue; // se deforma por el camino: se queda quieto
        }
        let mut motion = Motion::default();
        for i in needed(&poses) {
            motion.set(lo + i as u32, poses[i]);
            motion.set_ease(lo + i as u32, Ease::Linear);
        }
        end = end.max(hi);
        Shared::make_mut(&mut scene.objects[object]).motion = motion;
    }
    end
}

/// Fotogramas que hacen falta para que los demás salgan por interpolación lineal.
pub(crate) fn needed<const N: usize>(poses: &[[f32; N]]) -> Vec<usize> {
    const LONGEST: usize = 240;
    let straight = |a: usize, b: usize| {
        (a + 1..b).all(|i| {
            let t = (i - a) as f32 / (b - a) as f32;
            (0..N).all(|k| (poses[a][k] + (poses[b][k] - poses[a][k]) * t - poses[i][k]).abs() < 1e-4)
        })
    };
    let mut kept = vec![0];
    for i in 1..poses.len() {
        let from = *kept.last().unwrap();
        if i + 1 == poses.len() || i - from >= LONGEST || !straight(from, i + 1) {
            kept.push(i);
        }
    }
    kept
}

pub(crate) struct File<'a> {
    root: &'a Json,
    buffers: Vec<Vec<u8>>,
    warnings: Vec<String>,
}

impl File<'_> {
    fn view(&self, index: usize) -> Option<(&[u8], usize)> {
        let view = self.root.get("bufferViews").list().get(index)?;
        let buffer = self.buffers.get(view.get("buffer").index()?)?;
        let start = view.get("byteOffset").index().unwrap_or(0);
        let end = start.checked_add(view.get("byteLength").index()?)?;
        Some((buffer.get(start..end)?, view.get("byteStride").index().unwrap_or(0)))
    }

    /// Los elementos de un accesor, de `N` números cada uno.
    pub fn accessor<const N: usize>(&self, index: usize) -> Option<Vec<[f64; N]>> {
        let a = self.root.get("accessors").list().get(index)?;
        let parts = match a.get("type").text()? {
            "SCALAR" => 1,
            "VEC2" => 2,
            "VEC3" => 3,
            "VEC4" => 4,
            "MAT4" => 16,
            _ => return None,
        };
        let count = a.get("count").index()?;
        if parts != N || a.has("sparse") {
            return None;
        }
        let kind = a.get("componentType").index()?;
        let (size, top) = match kind {
            5120 => (1, 127.0),
            5121 => (1, 255.0),
            5122 => (2, 32767.0),
            5123 => (2, 65535.0),
            5125 | 5126 => (4, 1.0),
            _ => return None,
        };
        let scale = if *a.get("normalized") == Json::Bool(true) { 1.0 / top } else { 1.0 };
        let (view, stride) = self.view(a.get("bufferView").index()?)?;
        let bytes = view.get(a.get("byteOffset").index().unwrap_or(0)..)?;
        let stride = if stride == 0 { size * N } else { stride };
        // Antes de reservar: un archivo falso no debe agotar la memoria.
        if count > 0 && (count - 1).checked_mul(stride)?.checked_add(size * N)? > bytes.len() {
            return None;
        }
        let number = |b: &[u8]| match kind {
            5120 => b[0] as i8 as f64,
            5121 => b[0] as f64,
            5122 => i16::from_le_bytes([b[0], b[1]]) as f64,
            5123 => u16::from_le_bytes([b[0], b[1]]) as f64,
            5125 => u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as f64,
            _ => f32::from_le_bytes([b[0], b[1], b[2], b[3]]) as f64,
        };
        let element = |i: usize| std::array::from_fn(|k| number(&bytes[i * stride + k * size..]) * scale);
        Some((0..count).map(element).collect())
    }

    /// `None` si son puntos o líneas.
    fn primitive(&self, primitive: &Json) -> Result<Option<Shape>, String> {
        let mode = primitive.get("mode").index().unwrap_or(4);
        if !(4..=6).contains(&mode) {
            return Ok(None);
        }
        let attributes = primitive.get("attributes");
        let points = attributes.get("POSITION").index().and_then(|i| self.accessor::<3>(i)).ok_or(CUT)?;
        let vector = |p: [f64; 3]| vec3(p[0] as f32, p[1] as f32, p[2] as f32);
        // glTF repite los vértices en cada esquina con otra normal, y así la malla no se
        // podría modelar: se unen los que están en el mismo sitio.
        let places: Vec<Vec3> = points.iter().map(|&p| vector(p)).collect();
        let keys: Vec<_> = places.iter().map(|p| p.to_array().map(|c| (c + 0.0).to_bits())).collect();
        let (welded, firsts) = unique(&keys);
        let positions: Vec<Vec3> = firsts.iter().map(|&i| places[i as usize]).collect();
        let order: Vec<u32> = match primitive.get("indices").index() {
            Some(i) => self.accessor::<1>(i).ok_or(CUT)?.iter().map(|v| v[0] as u32).collect(),
            None => (0..points.len() as u32).collect(),
        };
        if order.iter().any(|&i| i as usize >= points.len()) {
            return Err(CUT.into());
        }
        let list: Vec<[u32; 3]> = match mode {
            4 => order.as_chunks::<3>().0.to_vec(),
            5 => (order.windows(3).enumerate())
                .map(|(i, w)| if i % 2 == 0 { [w[0], w[1], w[2]] } else { [w[1], w[0], w[2]] })
                .collect(),
            _ => order.get(1..).unwrap_or_default().windows(2).map(|w| [order[0], w[0], w[1]]).collect(),
        };
        // Al unir vértices, los triángulos sin área se quedan en una línea.
        let list: Vec<[u32; 3]> = list
            .into_iter()
            .filter(|t| {
                let [a, b, c] = t.map(|i| welded[i as usize]);
                a != b && b != c && c != a
            })
            .collect();
        if list.is_empty() {
            return Ok(None);
        }

        let normals = attributes.get("NORMAL").index().and_then(|i| self.accessor::<3>(i));
        let normals = normals.filter(|n| n.len() == points.len());
        // Se ve suave si las normales no son las de cada cara.
        let bent = normals.map_or(0, |normals| {
            let bent = |t: &&[u32; 3]| {
                let [a, b, c] = t.map(|i| vector(points[i as usize]));
                let flat = (b - a).cross(c - a).normalized();
                t.iter().any(|&i| vector(normals[i as usize]).normalized().dot(flat) < 0.9995)
            };
            list.iter().filter(bent).count()
        });
        let smooth = bent * 20 > list.len();

        let set = primitive_uv_set(self.root, primitive);
        let uvs = attributes.get(&set).index().and_then(|i| self.accessor::<2>(i));
        let influences = self.influences(attributes, &welded, positions.len()).map(Arc::new);
        let mesh = Mesh::new(positions, list.iter().map(|t| t.map(|i| welded[i as usize])).collect())?;
        let mesh = match uvs.filter(|u| u.len() == points.len()) {
            Some(uvs) => {
                // Aquí V crece hacia arriba y en glTF, hacia abajo.
                let uv = |i: u32| [uvs[i as usize][0] as f32, 1.0 - uvs[i as usize][1] as f32];
                mesh.with_uvs(list.iter().map(|t| t.map(uv)).collect())?
            }
            None => mesh,
        };
        Ok(Some(Shape { mesh: Arc::new(mesh), smooth, influences }))
    }

    /// Los huesos de cada vértice ya unido. Los que se unen suelen tener los mismos.
    fn influences(&self, attributes: &Json, welded: &[u32], count: usize) -> Option<Vec<Influence>> {
        let set = |number: usize| {
            let [bones, parts] = ["JOINTS", "WEIGHTS"].map(|name| {
                let list = self.accessor::<4>(attributes.get(&format!("{name}_{number}")).index()?)?;
                (list.len() == welded.len()).then_some(list)
            });
            Some((bones?, parts?))
        };
        let (first, second) = (set(0)?, set(1));
        let mut out = vec![[(0, 0.0); 8]; count];
        for (i, &v) in welded.iter().enumerate().rev() {
            for (s, (bones, parts)) in std::iter::once(&first).chain(&second).enumerate() {
                for k in 0..4 {
                    out[v as usize][s * 4 + k] = (bones[i][k] as u32, parts[i][k] as f32);
                }
            }
        }
        Some(out)
    }

    /// Movimientos de la primera animación.
    fn channels(&self) -> Vec<Channel> {
        let Some(animation) = self.root.get("animations").list().first() else { return Vec::new() };
        let nodes = self.root.get("nodes").list().len();
        let read = |channel: &Json| {
            let target = channel.get("target");
            let (node, path) = (target.get("node").index()?, target.get("path").text()?);
            let sampler = animation.get("samplers").list().get(channel.get("sampler").index()?)?;
            let times = self.accessor::<1>(sampler.get("input").index()?)?;
            let output = sampler.get("output").index()?;
            let short = |v: [f64; 3]| [v[0] as f32, v[1] as f32, v[2] as f32, 0.0];
            let mut values: Vec<[f32; 4]> = match path {
                "rotation" => self.accessor::<4>(output)?.iter().map(|v| v.map(|c| c as f32)).collect(),
                "translation" | "scale" => self.accessor::<3>(output)?.into_iter().map(short).collect(),
                _ => return None,
            };
            let mode = sampler.get("interpolation").text().unwrap_or("LINEAR");
            if mode == "CUBICSPLINE" {
                // Entre dos pendientes va el valor.
                values = values.as_chunks::<3>().0.iter().map(|c| c[1]).collect();
            }
            let times: Vec<f32> = times.iter().map(|t| t[0] as f32).collect();
            let valid = node < nodes
                && !times.is_empty()
                && times.len() == values.len()
                && times.iter().all(|t| t.is_finite() && *t >= 0.0)
                && times.is_sorted();
            valid.then(|| Channel { node, path: path.into(), times, values, hold: mode == "STEP" })
        };
        let mut all: Vec<Channel> = animation.get("channels").list().iter().filter_map(read).collect();
        all.sort_by_key(|c| c.node);
        all
    }

    fn materials(&mut self, read: Read) -> Vec<Finish> {
        let mut images: HashMap<usize, Option<Arc<Texture>>> = HashMap::new();
        let mut result = Vec::new();
        for m in self.root.get("materials").list() {
            let pbr = m.get("pbrMetallicRoughness");
            let factor = |j: &Json, name: &str, default: f32| j.get(name).number().unwrap_or(default);
            let unit = |v: f32| v.clamp(0.0, 1.0);
            let [r, g, b, _] = pbr.get("baseColorFactor").numbers().unwrap_or([1.0; 4]);
            let extra = m.get("extensions");
            let mut material = Material {
                color: [r, g, b].map(unit),
                metallic: unit(factor(pbr, "metallicFactor", 1.0)),
                roughness: unit(factor(pbr, "roughnessFactor", 1.0)),
                glass: unit(factor(extra.get("KHR_materials_transmission"), "transmissionFactor", 0.0)),
                ior: factor(extra.get("KHR_materials_ior"), "ior", 1.5).clamp(1.0, 4.0),
                ..Default::default()
            };
            let mut slot = pbr.get("baseColorTexture");
            let light = m.get("emissiveFactor").numbers().unwrap_or([0.0f32; 3]);
            let top = light.into_iter().fold(0.0, f32::max);
            if top > 0.0 {
                let strength = factor(extra.get("KHR_materials_emissive_strength"), "emissiveStrength", 1.0);
                if m.has("emissiveTexture") {
                    // Casi siempre es un detalle, como una pantalla. Aquí todo el
                    // objeto emite por igual, así que solo se admite si no hay más color.
                    if !slot.has("index") {
                        slot = m.get("emissiveTexture");
                        (material.emission, material.color) = (top * strength, light.map(|c| unit(c / top)));
                    }
                } else {
                    (material.emission, material.color) = (top * strength, light.map(|c| unit(c / top)));
                }
            }
            let mut open = |slot: &Json| {
                let source = self.root.get("textures").list().get(slot.get("index").index()?)?;
                let i = source.get("source").index()?;
                images
                    .entry(i)
                    .or_insert_with(|| match self.image(i, read) {
                        Ok(image) => Some(Arc::new(image)),
                        Err(error) => {
                            self.warnings.push(error);
                            None
                        }
                    })
                    .clone()
            };
            let texture = open(slot);
            let surface = pbr.get("metallicRoughnessTexture");
            let data = open(surface);
            let maps = Maps { relief: open(m.get("normalTexture")), roughness: data.clone(), metallic: data };
            material.relief = factor(m.get("normalTexture"), "scale", 1.0);
            if texture.is_some() {
                material.pattern = Pattern::Image;
            }
            // Aquí las repeticiones son las mismas para todas las imágenes.
            let first = [slot, surface, m.get("normalTexture")].into_iter().find(|s| s.has("index"));
            let transform = first.map(|s| s.get("extensions").get("KHR_texture_transform"));
            if let Some([u, _]) = transform.and_then(|t| t.get("scale").numbers::<2>()) {
                material.pattern_scale = u;
            }
            result.push(Finish { material, texture, maps });
        }
        result
    }

    fn image(&self, index: usize, read: Read) -> Result<Texture, String> {
        let image = self.root.get("images").list().get(index).ok_or(CUT)?;
        let uri = image.get("uri").text();
        let bytes = match uri {
            Some(uri) => fetch(uri, read)?,
            None => image.get("bufferView").index().and_then(|i| self.view(i)).ok_or(CUT)?.0.to_vec(),
        };
        let file = uri.filter(|u| !u.starts_with("data:"));
        let name = image.get("name").text().or(file).unwrap_or("imagen");
        Texture::new(name, bytes).map_err(|e| format!("{name}: {e}"))
    }
}

/// Nombre del juego de UV que usa la imagen del color.
fn primitive_uv_set(root: &Json, primitive: &Json) -> String {
    let material = primitive.get("material").index();
    let material = material.and_then(|i| root.get("materials").list().get(i));
    let slot = material.and_then(|m| {
        let pbr = m.get("pbrMetallicRoughness");
        let slots = [pbr.get("baseColorTexture"), pbr.get("metallicRoughnessTexture"), m.get("normalTexture")];
        slots.into_iter().find(|s| s.has("index"))
    });
    format!("TEXCOORD_{}", slot.and_then(|s| s.get("texCoord").index()).unwrap_or(0))
}

// ---------------------------------------------------------------- escritura

#[derive(Default)]
struct Writer {
    binary: Vec<u8>,
    views: Vec<Json>,
    accessors: Vec<Json>,
}

impl Writer {
    fn view(&mut self, bytes: &[u8], target: Option<usize>) -> usize {
        self.binary.resize(self.binary.len().next_multiple_of(4), 0);
        let mut view = vec![
            ("buffer".to_string(), Json::from(0)),
            ("byteOffset".into(), self.binary.len().into()),
            ("byteLength".into(), bytes.len().into()),
        ];
        view.extend(target.map(|t| ("target".to_string(), t.into())));
        self.binary.extend(bytes);
        self.views.push(Json::Object(view));
        self.views.len() - 1
    }

    /// `target` indica para qué se usa: 34962 son atributos de vértices.
    fn floats<const N: usize>(&mut self, items: &[[f32; N]], kind: &str, bounds: bool, target: Option<usize>) -> Json {
        let bytes: Vec<u8> = items.as_flattened().iter().flat_map(|v| v.to_le_bytes()).collect();
        let view = self.view(&bytes, target);
        let mut accessor = vec![
            ("bufferView".to_string(), view.into()),
            ("componentType".into(), 5126.into()),
            ("count".into(), items.len().into()),
            ("type".into(), kind.into()),
        ];
        if bounds {
            let limit = |start: f32, pick: fn(f32, f32) -> f32| {
                items.iter().fold([start; N], |m, v| std::array::from_fn(|i| pick(m[i], v[i])))
            };
            accessor.push(("min".into(), limit(f32::INFINITY, f32::min).into()));
            accessor.push(("max".into(), limit(f32::NEG_INFINITY, f32::max).into()));
        }
        self.accessors.push(Json::Object(accessor));
        (self.accessors.len() - 1).into()
    }

    /// Atributos e índices de una malla. Cada esquina con otra UV es otro vértice.
    /// `weights`, si no está vacío, son los huesos de cada vértice.
    fn mesh(&mut self, mesh: &Mesh, smooth: bool, weights: &[Weight]) -> (Json, Json) {
        let normals: &[Vec3] = if smooth { mesh.vertex_normals() } else { &[] };
        let corners = mesh.triangles().as_flattened();
        let uv = |i: usize| mesh.uvs().map_or([0.0; 2], |uvs| uvs.as_flattened()[i]);
        let key = |(i, &v): (usize, &u32)| {
            let [x, y] = uv(i).map(f32::to_bits);
            [v, x, y]
        };
        let (numbers, firsts) = unique(&corners.iter().enumerate().map(key).collect::<Vec<_>>());
        let vertices: Vec<(u32, Uv)> = firsts.iter().map(|&i| (corners[i as usize], uv(i as usize))).collect();
        let indices: Vec<u8> = numbers.iter().flat_map(|i| i.to_le_bytes()).collect();
        let positions: Vec<_> =
            vertices.iter().map(|&(v, _)| mesh.positions()[v as usize].to_array()).collect();
        let mut attributes = vec![("POSITION".to_string(), self.floats(&positions, "VEC3", true, Some(34962)))];
        if smooth {
            // La norma exige longitud 1; un vértice sin normal mira hacia arriba.
            let unit = |n: Vec3| if n == Vec3::ZERO { Vec3::Y } else { n };
            let list: Vec<_> = vertices.iter().map(|&(v, _)| unit(normals[v as usize]).to_array()).collect();
            attributes.push(("NORMAL".into(), self.floats(&list, "VEC3", false, Some(34962))));
        }
        if mesh.uvs().is_some() {
            let list: Vec<_> = vertices.iter().map(|&(_, [u, v])| [u, 1.0 - v]).collect();
            attributes.push(("TEXCOORD_0".into(), self.floats(&list, "VEC2", false, Some(34962))));
        }
        if !weights.is_empty() {
            let own = || vertices.iter().map(|&(v, _)| &weights[v as usize]);
            // Un hueso sin parte debe ser el 0.
            let bones: Vec<u8> =
                own().flat_map(|w| [0, 1, 2, 3].map(|i| if w.parts[i] > 0.0 { w.bones[i] } else { 0 })).collect();
            let view = self.view(&bones, Some(34962));
            self.accessors.push(Json::from([
                ("bufferView", view.into()),
                ("componentType", 5121.into()),
                ("count", vertices.len().into()),
                ("type", "VEC4".into()),
            ]));
            attributes.push(("JOINTS_0".into(), (self.accessors.len() - 1).into()));
            let parts: Vec<_> = own().map(|w| w.parts).collect();
            attributes.push(("WEIGHTS_0".into(), self.floats(&parts, "VEC4", false, Some(34962))));
        }
        let view = self.view(&indices, Some(34963));
        self.accessors.push(Json::from([
            ("bufferView", view.into()),
            ("componentType", 5125.into()),
            ("count", (indices.len() / 4).into()),
            ("type", "SCALAR".into()),
        ]));
        (Json::Object(attributes), (self.accessors.len() - 1).into())
    }
}

/// Cuaternión (x, y, z, w) de una rotación.
fn quaternion(m: &Affine) -> [f32; 4] {
    // Se parte de la componente mayor para no dividir entre casi cero.
    let (a, b, c) = (m.x.x, m.y.y, m.z.z);
    let squares = [1.0 + a - b - c, 1.0 - a + b - c, 1.0 - a - b + c, 1.0 + a + b + c];
    let big = (0..4).max_by(|&i, &j| squares[i].total_cmp(&squares[j])).unwrap_or(3);
    let (xy, yz, zx) = (m.x.y + m.y.x, m.y.z + m.z.y, m.z.x + m.x.z);
    let (wx, wy, wz) = (m.y.z - m.z.y, m.z.x - m.x.z, m.x.y - m.y.x);
    let q = match big {
        0 => [squares[0], xy, zx, wx],
        1 => [xy, squares[1], yz, wy],
        2 => [zx, yz, squares[2], wz],
        _ => [wx, wy, wz, squares[3]],
    };
    let scale = 1.0 / q.iter().map(|c| c * c).sum::<f32>().sqrt();
    q.map(|c| c * scale)
}

/// Rugosidad y metal en una sola imagen, como pide glTF.
fn joined(roughness: Option<&Texture>, metallic: Option<&Texture>) -> Vec<u8> {
    let size = |t: Option<&Texture>| t.map_or((1, 1), Texture::size);
    let (a, b) = (size(roughness), size(metallic));
    let (w, h) = (a.0.max(b.0), a.1.max(b.1));
    let at = |t: Option<&Texture>, x: usize, y: usize, channel: usize| {
        t.map_or(255, |t| {
            let (tw, th, pixels) = &t.levels[0];
            pixels[y * th / h * tw + x * tw / w].to_le_bytes()[channel] as u32
        })
    };
    let pixel = |i: usize| {
        let (x, y) = (i % w, i / w);
        0xFF0000 | at(roughness, x, y, 1) << 8 | at(metallic, x, y, 2)
    };
    edilpir_scene::encode_png(w, h, &(0..w * h).map(pixel).collect::<Vec<_>>())
}

/// Tiempos, posición, giro y escala.
type Baked = (Vec<[f32; 1]>, Vec<[f32; 3]>, Vec<[f32; 4]>, Vec<[f32; 3]>);

type BakedTurns = (Vec<[f32; 1]>, Vec<[f32; 4]>);

/// Giros de un hueso, con uno por fotograma.
fn baked_turns(bone: &Bone, fps: u32) -> Option<BakedTurns> {
    let (first, last) = (bone.track.frames().next()?, bone.track.frames().last()?);
    let (mut times, mut turns) = (vec![], Vec::new());
    for f in first..=last {
        let turn = Vec3::from_array(bone.track.at(f as f32)?);
        times.push([f as f32 / fps as f32]);
        turns.push(shortest(quaternion(&Affine::rotation(turn)), turns.last()));
    }
    Some((times, turns))
}

/// Por el camino corto: q y -q son el mismo giro.
fn shortest(q: [f32; 4], last: Option<&[f32; 4]>) -> [f32; 4] {
    let away = last.is_some_and(|l| (0..4).map(|i| l[i] * q[i]).sum::<f32>() < 0.0);
    if away { q.map(|c| -c) } else { q }
}

/// Animación de un objeto, con un valor por fotograma.
fn baked(object: &Object, fps: u32) -> Option<Baked> {
    let motion = &object.motion;
    let (first, last) = (motion.frames().next()?, motion.frames().last()?);
    let (mut times, mut places, mut turns, mut scales) = (vec![], vec![], Vec::<[f32; 4]>::new(), vec![]);
    for f in first..=last {
        let t = Transform::from_values(motion.at(f as f32)?);
        let q = shortest(quaternion(&Affine::rotation(t.rotation)), turns.last());
        times.push([f as f32 / fps as f32]);
        places.push(t.position.to_array());
        turns.push(q);
        scales.push(t.scale.to_array());
    }
    Some((times, places, turns, scales))
}

pub fn glb(scene: &Scene) -> Result<Vec<u8>, String> {
    let mut w = Writer::default();
    let (mut nodes, mut meshes, mut materials) = (Vec::new(), Vec::new(), Vec::new());
    // Por las imágenes de las que procede: el metal y la rugosidad pueden ser dos.
    let mut images: Vec<([*const Texture; 2], Json)> = Vec::new();
    let (mut samplers, mut channels) = (Vec::new(), Vec::new());
    // Los objetos que comparten malla comparten también sus datos.
    let mut shapes: HashMap<(*const Mesh, bool), (Json, Json)> = HashMap::new();
    let mut alive = Vec::new(); // para que las direcciones no se repitan
    let (mut roots, mut skins) = (Vec::new(), Vec::new());
    for object in scene.objects.iter().filter(|o| !o.mesh.triangles().is_empty()) {
        // Con modificadores, los vértices que se ven no son los que mueven los
        // huesos: se exporta la malla como está ahora.
        let boned = !object.bones().is_empty() && !object.modifiers().is_active();
        let mut rest = boned.then(|| object.at_rest());
        let mesh = with_visible_uvs(rest.as_ref().unwrap_or(object));
        let weights = rest.as_mut().and_then(|o| Shared::make_mut(o).weights()).filter(|w| w.len() == mesh.positions().len());
        let skinned = weights.is_some();
        let (attributes, indices) = if let Some(weights) = weights {
            w.mesh(&mesh, object.smooth, &weights)
        } else {
            let shape = shapes.entry((Arc::as_ptr(&mesh), object.smooth));
            shape.or_insert_with(|| w.mesh(&mesh, object.smooth, &[])).clone()
        };
        alive.push(mesh);
        let m = &object.material;
        let [r, g, b] = plain_color(object);
        let mut pbr = vec![
            ("baseColorFactor".to_string(), Json::from([r, g, b, 1.0])),
            ("metallicFactor".into(), m.metallic.into()),
            ("roughnessFactor".into(), m.roughness.into()),
        ];
        let mut picture = |key: [*const Texture; 2], name: &str, make: &dyn Fn() -> (Vec<u8>, &'static str)| {
            let known = images.iter().position(|(k, _)| *k == key);
            let index = known.unwrap_or_else(|| {
                let (bytes, kind) = make();
                let kind = if kind == "jpg" { "image/jpeg" } else { "image/png" };
                let view = w.view(&bytes, None);
                images.push((key, Json::from([
                    ("name", name.into()),
                    ("mimeType", kind.into()),
                    ("bufferView", view.into()),
                ])));
                images.len() - 1
            });
            ("index".to_string(), Json::from(index))
        };
        let nothing = std::ptr::null();
        let whole = |t: &Texture| {
            let (bytes, kind) = t.picture();
            (bytes.into_owned(), kind)
        };
        let mut slot = None;
        if let Some(t) = object.texture.as_ref().filter(|_| m.pattern == Pattern::Image) {
            let texture = Json::Object(vec![picture([Arc::as_ptr(t), nothing], &t.name, &|| whole(t))]);
            pbr.push(("baseColorTexture".into(), texture.clone()));
            slot = Some(texture);
        }
        let Maps { relief, roughness, metallic } = &object.maps;
        let bump = relief.as_ref().map(|t| {
            let index = picture([Arc::as_ptr(t), nothing], &t.name, &|| whole(t));
            Json::Object(vec![index, ("scale".into(), m.relief.into())])
        });
        if let Some(t) = roughness.as_ref().or(metallic.as_ref()) {
            let [a, b] = [roughness, metallic].map(|t| t.as_ref().map_or(nothing, Arc::as_ptr));
            let index = if a == b {
                picture([a, nothing], &t.name, &|| whole(t))
            } else {
                picture([a, b], &t.name, &|| (joined(roughness.as_deref(), metallic.as_deref()), "png"))
            };
            pbr.push(("metallicRoughnessTexture".into(), Json::Object(vec![index])));
        }
        let mut extensions = Vec::new();
        let mut one = |name: &str, field: &str, value: f32| {
            extensions.push((name.to_string(), Json::from([(field, value.into())])));
        };
        if m.glass > 0.0 {
            one("KHR_materials_transmission", "transmissionFactor", m.glass);
            one("KHR_materials_ior", "ior", m.ior);
        }
        if m.emission > 1.0 {
            one("KHR_materials_emissive_strength", "emissiveStrength", m.emission);
        }
        let mut material = vec![
            ("name".to_string(), object.name.as_str().into()),
            ("pbrMetallicRoughness".into(), Json::Object(pbr)),
            ("doubleSided".into(), Json::Bool(true)),
        ];
        material.extend(bump.map(|b| ("normalTexture".to_string(), b)));
        if m.emission > 0.0 {
            material.push(("emissiveFactor".into(), [r, g, b].map(|c| c * m.emission.min(1.0)).into()));
            material.extend(slot.map(|t| ("emissiveTexture".to_string(), t)));
        }
        if !extensions.is_empty() {
            material.push(("extensions".into(), Json::Object(extensions)));
        }
        let index = materials.len();
        materials.push(Json::Object(material));
        meshes.push(Json::from([
            ("name", object.name.as_str().into()),
            ("primitives", vec![Json::from([
                ("attributes", attributes),
                ("indices", indices),
                ("material", index.into()),
            ])].into()),
        ]));
        let mut animate = |node: usize, path: &str, input: &Json, output: Json| {
            channels.push(Json::from([
                ("sampler", samplers.len().into()),
                ("target", Json::from([("node", node.into()), ("path", path.into())])),
            ]));
            samplers.push(Json::from([("input", input.clone()), ("output", output)]));
        };
        let node = nodes.len();
        roots.push(Json::from(node));
        if let Some((times, places, turns, scales)) = baked(object, scene.timeline.fps) {
            let input = w.floats(&times, "SCALAR", true, None);
            animate(node, "translation", &input, w.floats(&places, "VEC3", false, None));
            animate(node, "rotation", &input, w.floats(&turns, "VEC4", false, None));
            animate(node, "scale", &input, w.floats(&scales, "VEC3", false, None));
        }
        let t = &object.transform;
        let place = [
            ("translation", t.position.to_array().into()),
            ("rotation", quaternion(&Affine::rotation(t.rotation)).into()),
            ("scale", t.scale.to_array().into()),
        ];
        if !skinned {
            let own = [("name", object.name.as_str().into()), ("mesh", index.into())];
            nodes.push(own.into_iter().chain(place).collect::<Vec<_>>().into());
            continue;
        }
        // El objeto lleva dentro la malla y, a su lado, los huesos.
        let bones = object.bones();
        let slot = |bone: usize| Json::from(node + 2 + bone);
        let children = |parent: Option<usize>| -> Vec<Json> {
            (0..bones.len()).filter(|&b| bones[b].parent() == parent).map(slot).collect()
        };
        let inside: Vec<Json> = std::iter::once((node + 1).into()).chain(children(None)).collect();
        let own = [("name", object.name.as_str().into()), ("children", inside.into())];
        nodes.push(own.into_iter().chain(place).collect::<Vec<_>>().into());
        nodes.push(Json::from([
            ("name", object.name.as_str().into()),
            ("mesh", index.into()),
            ("skin", skins.len().into()),
        ]));
        let mut binds = Vec::new();
        for (i, bone) in bones.iter().enumerate() {
            let from = bone.parent().map_or(Vec3::ZERO, |p| bones[p].head);
            let mut own = vec![
                ("name", bone.name.as_str().into()),
                ("translation", (bone.head - from).to_array().into()),
                ("rotation", quaternion(&Affine::rotation(bone.turn)).into()),
                // La norma no dice dónde acaba un hueso.
                ("extras", Json::from([("edilpir_bone", (bone.tail - bone.head).to_array().into())])),
            ];
            let inside = children(Some(i));
            if !inside.is_empty() {
                own.push(("children", inside.into()));
            }
            nodes.push(own.into());
            let h = bone.head;
            binds.push([1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, -h.x, -h.y, -h.z, 1.0]);
            if let Some((times, turns)) = baked_turns(bone, scene.timeline.fps) {
                let input = w.floats(&times, "SCALAR", true, None);
                animate(node + 2 + i, "rotation", &input, w.floats(&turns, "VEC4", false, None));
            }
        }
        skins.push(Json::from([
            ("joints", (0..bones.len()).map(slot).collect::<Vec<_>>().into()),
            ("inverseBindMatrices", w.floats(&binds, "MAT4", false, None)),
        ]));
    }
    if nodes.is_empty() {
        return Err("No hay nada que exportar".into());
    }
    w.binary.resize(w.binary.len().next_multiple_of(4), 0);
    let mut root = vec![
        ("asset".to_string(), Json::from([("version", "2.0".into()), ("generator", "Edilpir".into())])),
        ("scene".into(), 0.into()),
        ("scenes".into(), vec![Json::from([(
            "nodes",
            roots.into(),
        )])].into()),
        ("nodes".into(), nodes.into()),
        ("meshes".into(), meshes.into()),
        ("materials".into(), materials.into()),
        ("accessors".into(), w.accessors.into()),
        ("bufferViews".into(), w.views.into()),
        ("buffers".into(), vec![Json::from([("byteLength", w.binary.len().into())])].into()),
    ];
    if !skins.is_empty() {
        root.push(("skins".into(), skins.into()));
    }
    if !images.is_empty() {
        let source = |i: usize| Json::from([("source", i.into())]);
        root.push(("textures".into(), (0..images.len()).map(source).collect::<Vec<_>>().into()));
        root.push(("images".into(), images.into_iter().map(|(_, i)| i).collect::<Vec<_>>().into()));
    }
    if !channels.is_empty() {
        let animation = Json::from([("channels", channels.into()), ("samplers", samplers.into())]);
        root.push(("animations".into(), vec![animation].into()));
    }
    // Quien no conozca estas extensiones puede abrir el archivo igualmente.
    let used: Vec<Json> = KNOWN[..3]
        .iter()
        .filter(|name| {
            let list = root.iter().find(|(n, _)| n == "materials").map_or(&[][..], |(_, m)| m.list());
            list.iter().any(|m| m.get("extensions").has(name))
        })
        .map(|&n| n.into())
        .collect();
    if !used.is_empty() {
        root.push(("extensionsUsed".into(), used.into()));
    }
    let mut text = Json::Object(root).write().into_bytes();
    text.resize(text.len().next_multiple_of(4), b' ');
    let total = 12 + 8 + text.len() + 8 + w.binary.len();
    if total > u32::MAX as usize {
        return Err("la escena no cabe en un archivo .glb, que admite hasta 4 GB".into());
    }
    let mut out = Vec::with_capacity(total);
    for word in [MAGIC, 2, total as u32, text.len() as u32, JSON] {
        out.extend(word.to_le_bytes());
    }
    out.extend(text);
    out.extend((w.binary.len() as u32).to_le_bytes());
    out.extend(BIN.to_le_bytes());
    out.extend(w.binary);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::cube;

    fn nothing(name: &str) -> Result<Vec<u8>, String> {
        Err(format!("{name}: no está"))
    }

    #[test]
    fn base64_and_quaternions() {
        assert_eq!(base64("RWRpbHBpcg==").unwrap(), b"Edilpir");
        assert!(base64("a*b").is_none());
        for angles in [Vec3::ZERO, vec3(3.1, 0.2, 0.0), vec3(0.0, 3.1, 0.1), vec3(0.1, 0.0, 3.1), vec3(1.0, -1.0, 2.0)] {
            let m = Affine::rotation(angles);
            let q = Json::from([("rotation", quaternion(&m).into())]);
            let back = local(&q);
            assert!((back.x - m.x).length() + (back.y - m.y).length() + (back.z - m.z).length() < 1e-5);
        }
    }

    /// Un triángulo por tira, incrustado, dentro de dos nodos con giro y escala
    /// desigual, que juntos deforman.
    #[test]
    fn nested_nodes_strips_and_embedded_buffers() {
        // Cuadrado (0,0) (1,0) (0,1) (1,1) en bytes, con relleno hasta 4.
        let text = r#"{"asset":{"version":"2.0"},"scenes":[{"nodes":[0]}],
            "nodes":[{"children":[1],"scale":[2,1,1]},{"name":"Hoja","mesh":0,"rotation":[0,0,0.38268343,0.92387953]}],
            "meshes":[{"primitives":[{"mode":5,"attributes":{"POSITION":0}},{"mode":1,"attributes":{"POSITION":0}}]}],
            "accessors":[{"bufferView":0,"componentType":5121,"count":4,"type":"VEC3"}],
            "bufferViews":[{"buffer":0,"byteLength":16,"byteStride":4}],
            "buffers":[{"byteLength":16,"uri":"data:application/octet-stream;base64,AAAAAAEAAAAAAQAAAQEAAA=="}]}"#;
        let scene = read(text.as_bytes(), "x", &nothing).unwrap().scene;
        assert_eq!(scene.objects.len(), 1);
        let o = &scene.objects[0];
        assert_eq!((o.name.as_str(), o.mesh.triangles().len(), o.transform), ("Hoja", 2, Transform::default()));
        let (lo, hi) = o.mesh.bounds().unwrap();
        let r = std::f32::consts::SQRT_2;
        assert!((lo - vec3(-r, 0.0, 0.0)).length() + (hi - vec3(r, r, 0.0)).length() < 1e-5, "{lo:?} {hi:?}");
        // Los dos triángulos miran hacia +Z.
        let normal = o.mesh.vertex_normals();
        assert!(normal.iter().all(|n| n.z > 0.99));
        assert!(read(text.replace("\"count\":4", "\"count\":5").as_bytes(), "x", &nothing).is_err());
        let extra = text.replacen('{', r#"{"extensionsRequired":["KHR_draco_mesh_compression"],"#, 1);
        assert!(read(extra.as_bytes(), "x", &nothing).unwrap_err().contains("draco"));
    }

    #[test]
    fn damage_never_panics() {
        let mut scene = Scene::default();
        let image = Texture::new("i", edilpir_scene::stored_png(1, 1, &[0, 9, 9, 9])).unwrap();
        let o = scene.add("Cubo", Arc::new(cube(1.0)), true);
        (o.material.pattern, o.texture) = (Pattern::Image, Some(Arc::new(image)));
        (o.material.emission, o.material.glass) = (3.0, 0.5);
        let good = glb(&scene).unwrap();
        assert_eq!(read(&good, "x", &nothing).unwrap().scene.objects.len(), 1);
        for i in 0..good.len() {
            _ = read(&good[..i], "x", &nothing);
            for change in [0x01, 0x10, 0x80] {
                let mut bad = good.clone();
                bad[i] ^= change;
                _ = read(&bad, "x", &nothing);
            }
        }
    }
}
