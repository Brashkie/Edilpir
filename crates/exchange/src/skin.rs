//! Esqueletos de glTF.
//!
//! En glTF cada hueso es un nodo con sus propios ejes, y la malla va donde la llevan
//! ellos sin contar su nodo: un vértice acaba en `Σ peso · G · B · p`, con `G` el
//! hueso en el mundo y `B` la inversa de donde estaba al unirlo a la malla. Aquí un
//! hueso solo gira alrededor de su principio, en el espacio del objeto. Se busca el
//! objeto `X` y los giros `D` con los que `X · D = G · B`.

use crate::gltf::{CUT, Channel, File, Local, decompose, needed, then};
use crate::json::Json;
use edilpir_math::{Affine, Vec3, nearest_turn, vec3};
use edilpir_scene::{Bone, Ease, MAX_BONES, Motion, Object, Transform, Weight};

/// Hasta ocho huesos de un vértice, por su puesto en la lista del esqueleto.
pub(crate) type Influence = [(u32, f32); 8];

/// Esqueleto listo para ponérselo a un objeto.
#[derive(Clone)]
pub(crate) struct Rig {
    bones: Vec<Bone>,
    /// El hueso de cada puesto de la lista del archivo.
    slots: Vec<usize>,
    transform: Transform,
    motion: Motion,
    /// Último fotograma con clave.
    pub end: u32,
    /// Si hay huesos que hacen algo más que girar.
    pub loose: bool,
}

/// Lo que hace falta para saber dónde está cada nodo en cada momento.
pub(crate) struct Stage<'a> {
    pub nodes: Vec<Local>,
    pub json: &'a [Json],
    pub parents: &'a [Option<usize>],
    /// En el orden de sus nodos.
    pub channels: &'a [Channel],
    pub fps: u32,
}

impl Stage<'_> {
    /// Un nodo y los que lo contienen, de dentro afuera. El límite corta los ciclos.
    pub fn chain(&self, node: usize) -> Vec<usize> {
        std::iter::successors(Some(node), |&n| self.parents[n]).take(self.nodes.len()).collect()
    }

    /// Un nodo respecto al que lo contiene. Sin fotograma, como está en el archivo.
    pub fn local(&self, node: usize, frame: Option<u32>) -> Local {
        let mut own = self.nodes[node];
        if let Some(frame) = frame {
            let time = frame as f32 / self.fps as f32;
            let first = self.channels.partition_point(|c| c.node < node);
            self.channels[first..].iter().take_while(|c| c.node == node).for_each(|c| own.set(&c.path, c.at(time)));
        }
        own
    }

    pub fn world(&self, chain: &[usize], frame: Option<u32>) -> Affine {
        chain.iter().rev().fold(Affine::IDENTITY, |p, &n| then(&p, &self.local(n, frame).matrix()))
    }

    /// Fotogramas entre los que se mueve alguno de estos nodos.
    pub fn span(&self, inside: impl Fn(usize) -> bool) -> Option<(u32, u32)> {
        const MAX_FRAMES: u32 = 10_000;
        let frame = |t: &f32| ((t * self.fps as f32).round() as u32).min(MAX_FRAMES);
        let times = || self.channels.iter().filter(|c| inside(c.node)).flat_map(|c| &c.times).map(frame);
        Some((times().min()?, times().max()?))
    }
}

fn close(a: Vec3, b: Vec3, slack: f32) -> bool {
    (a - b).length() <= slack
}

/// Gira alrededor de un punto.
fn around(turn: Vec3, center: Vec3) -> Affine {
    let mut m = Affine::rotation(turn);
    m.t = center - m.vector(center);
    m
}

pub(crate) fn rig(file: &File, stage: &Stage, skin: &Json) -> Result<Rig, String> {
    let joints: Option<Vec<usize>> = skin.get("joints").list().iter().map(Json::index).collect();
    let joints = joints.filter(|j| !j.is_empty() && j.iter().all(|&n| n < stage.nodes.len())).ok_or(CUT)?;
    if joints.len() > MAX_BONES {
        return Err(format!("tiene más de {MAX_BONES} huesos"));
    }
    // Primero los padres, y en lo demás el orden del archivo.
    let mut order: Vec<usize> = Vec::new();
    for &j in &joints {
        for n in stage.chain(j).into_iter().rev() {
            if joints.contains(&n) && !order.contains(&n) {
                order.push(n);
            }
        }
    }
    let bone = |node: usize| order.iter().position(|&n| n == node);
    let slots: Vec<usize> = joints.iter().filter_map(|&j| bone(j)).collect();
    let chains: Vec<Vec<usize>> = order.iter().map(|&n| stage.chain(n)).collect();
    let above = |i: usize| chains[i][1..].iter().find_map(|&n| bone(n)).filter(|&p| p < i);
    let parents: Vec<Option<usize>> = (0..order.len()).map(above).collect();

    let binds = match skin.get("inverseBindMatrices").index() {
        Some(i) => file.accessor::<16>(i).filter(|b| b.len() >= joints.len()).ok_or(CUT)?,
        None => {
            let mut one = [0.0; 16];
            [0, 5, 10, 15].into_iter().for_each(|i| one[i] = 1.0);
            vec![one; joints.len()]
        }
    };
    let column = |m: &[f64; 16], c: usize| vec3(m[c * 4] as f32, m[c * 4 + 1] as f32, m[c * 4 + 2] as f32);
    let bind = |node: &usize| {
        let m = &binds[joints.iter().position(|j| j == node)?];
        Some(Affine { x: column(m, 0), y: column(m, 1), z: column(m, 2), t: column(m, 3) })
    };
    let binds: Vec<Affine> = order.iter().filter_map(bind).collect();
    const FLAT: &str = "tiene huesos aplastados";
    let heads = binds.iter().map(|b| Some(b.inverse()?.t).filter(|h| h.is_finite()));
    let heads: Vec<Vec3> = heads.collect::<Option<_>>().ok_or(FLAT)?;
    let size = heads.iter().map(|h| (*h - heads[0]).length()).fold(0.0, f32::max).max(heads[0].length() * 0.1);
    let size = if size > 0.0 { size } else { 1.0 };

    // El objeto es lo que contiene al primer hueso. Lo que haya entre los dos cuando
    // el hueso no ha girado va también en el objeto, salvo que ya sea solo un giro
    // alrededor de su principio: entonces es su postura.
    let (root, outside) = (order[0], &chains[0][1..]);
    let start = stage.local(root, None).matrix();
    let gap = then(&start, &binds[0]);
    let turned = decompose(&gap).is_some_and(|t| close(t.scale, Vec3::ONE, 2e-3));
    let between = if turned && close(gap.point(heads[0]), heads[0], 1e-3 * size) { Affine::IDENTITY } else { gap };
    let object = |frame: Option<u32>| {
        // Si el primer hueso se desplaza, se desplaza el objeto.
        let mut shift = Affine::IDENTITY;
        shift.t = stage.local(root, frame).matrix().t - start.t;
        then(&stage.world(outside, frame), &then(&shift, &between))
    };

    let mut loose = false;
    let mut turns = |frame: Option<u32>, to_local: &Affine, last: &[Vec3]| -> Vec<Vec3> {
        let mut list: Vec<Vec3> = Vec::with_capacity(order.len());
        let mut done: Vec<Affine> = Vec::with_capacity(order.len());
        let mut worlds: Vec<Affine> = Vec::with_capacity(order.len());
        for (i, &node) in order.iter().enumerate() {
            // Desde el hueso que lo contiene, que ya está hecho.
            let chain = &chains[i];
            let stop = parents[i].and_then(|p| chain.iter().position(|&n| n == order[p]));
            let world = match (stop, parents[i]) {
                (Some(stop), Some(p)) => then(&worlds[p], &stage.world(&chain[..stop], frame)),
                _ => stage.world(chain, frame),
            };
            debug_assert_eq!(chain[0], node);
            worlds.push(world);
            let wanted = then(to_local, &then(&world, &binds[i]));
            let parent = parents[i].map_or(Affine::IDENTITY, |p| done[p]);
            // Al ser solo giros, la inversa es la traspuesta.
            let back = |v: Vec3| vec3(parent.x.dot(v), parent.y.dot(v), parent.z.dot(v));
            let columns = [wanted.x, wanted.y, wanted.z];
            loose |= columns.iter().any(|c| (c.length() - 1.0).abs() > 0.02);
            let x = columns[0].normalized();
            let y = (columns[1] - x * x.dot(columns[1])).normalized();
            let turn = Affine { x: back(x), y: back(y), z: back(x.cross(y)), t: Vec3::ZERO }.euler();
            let turn = if turn.is_finite() { nearest_turn(turn, last.get(i).copied().unwrap_or(Vec3::ZERO)) } else { Vec3::ZERO };
            // Los restos del redondeo no son una postura.
            let turn = if turn.length() < 1e-5 { Vec3::ZERO } else { turn };
            let own = then(&parent, &around(turn, heads[i]));
            loose |= !close(own.point(heads[i]), wanted.point(heads[i]), 0.01 * size);
            done.push(own);
            list.push(turn);
        }
        list
    };

    let bent = "no se puede separar en posición, giro y escala";
    let still = object(None);
    let (mut transform, to_local) = (decompose(&still).ok_or(bent)?, still.inverse().ok_or(FLAT)?);
    let mut pose = turns(None, &to_local, &[]);
    let mut frames: (u32, Vec<[f32; 9]>, Vec<Vec<Vec3>>) = (0, Vec::new(), Vec::new());
    let mut inside = vec![false; stage.nodes.len()];
    chains.iter().flatten().for_each(|&n| inside[n] = true);
    if let Some((lo, hi)) = stage.span(|n| inside[n]) {
        frames.0 = lo;
        for f in lo..=hi {
            let place = object(Some(f));
            let mut own = decompose(&place).ok_or(bent)?;
            let to_local = place.inverse().ok_or(FLAT)?;
            let last = frames.1.last().map_or(Vec3::ZERO, |l| vec3(l[3], l[4], l[5]));
            own.rotation = nearest_turn(own.rotation, last);
            let list = turns(Some(f), &to_local, frames.2.last().map_or(&[], Vec::as_slice));
            if own.to_values().iter().any(|v| !v.is_finite()) {
                return Err(bent.into());
            }
            frames.1.push(own.to_values());
            frames.2.push(list);
        }
        transform = Transform::from_values(frames.1[0]);
        pose.clone_from(&frames.2[0]);
    }

    let mut bones = Vec::new();
    let tails = tails(&heads, &parents, size);
    for (i, &node) in order.iter().enumerate() {
        let json = &stage.json[node];
        let name = json.get("name").text().map_or_else(|| format!("Hueso {}", i + 1), str::to_string);
        let length = json.get("extras").get("edilpir_bone").numbers().map(Vec3::from_array);
        let tail = length.filter(|l| l.is_finite() && *l != Vec3::ZERO).map_or(tails[i], |l| heads[i] + l);
        let mut bone = Bone::new(&name, parents[i], heads[i], tail);
        bone.turn = pose[i];
        let list: Vec<[f32; 3]> = frames.2.iter().map(|t| t[i].to_array()).collect();
        if list.iter().any(|t| *t != list[0]) {
            for k in needed(&list) {
                bone.track.set(frames.0 + k as u32, list[k]);
                bone.track.set_ease(frames.0 + k as u32, Ease::Linear);
            }
        }
        bones.push(bone);
    }
    let mut motion = Motion::default();
    if frames.1.iter().any(|v| (0..9).any(|i| (v[i] - frames.1[0][i]).abs() > 1e-5)) {
        for k in needed(&frames.1) {
            motion.set(frames.0 + k as u32, frames.1[k]);
            motion.set_ease(frames.0 + k as u32, Ease::Linear);
        }
    }
    let end = bones.iter().flat_map(|b| b.track.frames()).chain(motion.frames()).max().unwrap_or(0);
    Ok(Rig { bones, slots, transform, motion, end, loose })
}

/// glTF no dice dónde acaba un hueso: en el principio del que sigue, y los últimos,
/// en la dirección que traían.
fn tails(heads: &[Vec3], parents: &[Option<usize>], size: f32) -> Vec<Vec3> {
    let mut below = vec![1usize; heads.len()];
    for i in (0..heads.len()).rev() {
        if let Some(p) = parents[i] {
            below[p] += below[i];
        }
    }
    let far = |i: usize, j: usize| !close(heads[i], heads[j], 1e-3 * size);
    let next = |i: usize| (0..heads.len()).filter(|&c| parents[c] == Some(i) && far(i, c)).max_by_key(|&c| below[c]);
    let tail = |i: usize| match (next(i), parents[i].filter(|&p| far(i, p))) {
        (Some(c), _) => heads[c],
        (None, Some(p)) => heads[i] + (heads[i] - heads[p]) * 0.5,
        _ => heads[i] + Vec3::Y * (0.2 * size),
    };
    (0..heads.len()).map(tail).collect()
}

impl Rig {
    /// Le pone el esqueleto a un objeto con la malla del archivo.
    pub fn apply(&self, object: &mut Object, influences: &[Influence]) -> Result<(), String> {
        let weight = |list: &Influence| {
            let mut parts = [0.0f32; MAX_BONES];
            for &(slot, part) in list {
                if let Some(&bone) = self.slots.get(slot as usize)
                    && part.is_finite()
                {
                    parts[bone] += part.max(0.0);
                }
            }
            let mut w = Weight { bones: [0; 4], parts: [0.0; 4] };
            for k in 0..4 {
                let best = (0..self.bones.len()).max_by(|&a, &b| parts[a].total_cmp(&parts[b])).unwrap_or(0);
                (w.bones[k], w.parts[k]) = (best as u8, std::mem::take(&mut parts[best]));
            }
            // Los que no son de nadie van con el primero.
            if w.parts[0] <= 1e-6 {
                w = Weight { bones: [0; 4], parts: [1.0, 0.0, 0.0, 0.0] };
            }
            w
        };
        object.set_bones(self.bones.clone())?;
        if let Err(error) = object.set_weights(Some(influences.iter().map(weight).collect())) {
            object.set_bones(Vec::new())?;
            return Err(error);
        }
        (object.transform, object.motion) = (self.transform, self.motion.clone());
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::gltf::{glb, read};
    use edilpir_scene::{Scene, Shared};
    use std::sync::Arc;

    fn nothing(name: &str) -> Result<Vec<u8>, String> {
        Err(format!("{name}: no está"))
    }

    /// Una columna con dos brazos, posturas, animación y pesos retocados.
    pub(crate) fn figure() -> Scene {
        let mut scene = Scene::default();
        let mesh = edilpir_geometry::cylinder(0.4, 2.0, 12).subdivided().subdivided();
        let o = scene.add("Figura", Arc::new(mesh), true);
        let bone = |name: &str, parent, head, tail| Bone::new(name, parent, head, tail);
        let (low, middle, top) = (vec3(0.0, -1.0, 0.0), vec3(0.0, 0.0, 0.0), vec3(0.0, 0.8, 0.0));
        let bones = vec![
            bone("Columna", None, low, middle),
            bone("Pecho", Some(0), middle, top),
            bone("Brazo", Some(1), middle, vec3(0.4, 0.5, 0.0)),
            bone("Brazo", Some(1), middle, vec3(-0.4, 0.5, 0.0)),
            bone("Suelto", None, vec3(0.1, 0.2, 0.0), vec3(0.1, 0.9, 0.1)),
        ];
        o.set_bones(bones).unwrap();
        let stroke = |bone, mode| edilpir_scene::WeightStroke { center: top, radius: 0.7, bone, amount: 0.6, mode };
        assert!(o.paint_weights(&[stroke(3, edilpir_scene::WeightMode::Add), stroke(1, edilpir_scene::WeightMode::Remove)]));
        o.set_key(0);
        o.key_bones(2);
        (o.transform.position, o.transform.scale) = (vec3(3.0, 1.0, 0.0), vec3(1.0, 2.0, 1.0));
        o.transform.rotation.y = 0.8;
        o.set_key(10);
        let turns = [vec3(0.2, 0.0, 0.0), vec3(0.0, 0.5, -1.0), vec3(0.3, 0.0, 0.6), vec3(0.0, 1.2, 0.0), vec3(0.4, 0.0, 0.0)];
        o.turn_bones(&turns, 10);
        scene.pose(6.0);
        scene
    }

    fn places(scene: &Scene) -> Vec<Vec3> {
        let o = &scene.objects[0];
        o.mesh.positions().iter().map(|&p| o.transform.matrix().point(p)).collect()
    }

    #[test]
    fn a_skeleton_survives_a_round_trip() {
        let mut scene = figure();
        let back = read(&glb(&scene).unwrap(), "x", &nothing).unwrap();
        assert!(back.warnings.is_empty(), "{:?}", back.warnings);
        let mut back = back.scene;
        let (a, b) = (&scene.objects[0], &back.objects[0]);
        assert_eq!(a.bones().len(), b.bones().len());
        for (a, b) in a.bones().iter().zip(b.bones()) {
            assert_eq!((&a.name, a.parent()), (&b.name, b.parent()));
            assert!(close(a.head, b.head, 1e-5) && close(a.tail, b.tail, 1e-5), "{a:?} {b:?}");
        }
        // Los vértices se guardan en otro orden.
        for frame in 0..=12 {
            [&mut scene, &mut back].into_iter().for_each(|s| s.pose(frame as f32));
            let found = places(&back);
            for p in places(&scene) {
                let away = found.iter().map(|q| (*q - p).length()).fold(f32::MAX, f32::min);
                assert!(away < 2e-3, "{frame}: {p:?} a {away}");
            }
        }
        // Y otra vuelta más da lo mismo.
        let again = read(&glb(&back).unwrap(), "x", &nothing).unwrap().scene;
        assert_eq!(again.objects[0].bones().len(), 5);
    }

    /// Como los de otros programas: ejes propios en cada hueso, el esqueleto dentro
    /// de un nodo girado y encogido, los huesos sin orden y dos nodos que no lo son.
    #[test]
    fn skeletons_from_other_programs_bend_as_the_standard_says() {
        let armature = r#""rotation":[-0.70710678,0,0,0.70710678],"scale":[0.01,0.01,0.01],"translation":[2,0,1]"#;
        let text = |hip: &str, extra: &str| {
            let text = format!(
                r#"{{"asset":{{"version":"2.0"}},"scenes":[{{"nodes":[0]}}],"nodes":[
                {{"name":"Armadura",{armature},"children":[1,5]}},
                {{"name":"Cadera","translation":[0,0,100],"rotation":[0.5,0.5,0.5,0.5]{hip},"children":[2]}},
                {{"name":"en medio","translation":[0,20,0],"rotation":[0,0,0.38268343,0.92387953],"children":[3]}},
                {{"name":"Rodilla","translation":[0,30,0],"rotation":[0.38268343,0,0,0.92387953],"children":[4]}},
                {{"name":"Pie","translation":[0,40,5]}},
                {{"name":"Cuerpo","mesh":0,"skin":0,"translation":[9,9,9]}}],
                "skins":[{{"joints":[4,1,3],"inverseBindMatrices":3}}],
                "meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"JOINTS_0":1,"WEIGHTS_0":2}}}}]}}],
                "animations":[{{"channels":[
                    {{"sampler":0,"target":{{"node":3,"path":"rotation"}}}},
                    {{"sampler":1,"target":{{"node":1,"path":"translation"}}}}{extra}],
                  "samplers":[{{"input":4,"output":5}},{{"input":4,"output":6}},{{"input":4,"output":7}}]}}],
                "accessors":[
                {{"bufferView":0,"componentType":5126,"count":6,"type":"VEC3"}},
                {{"bufferView":1,"componentType":5123,"count":6,"type":"VEC4"}},
                {{"bufferView":2,"componentType":5121,"normalized":true,"count":6,"type":"VEC4"}},
                {{"bufferView":3,"componentType":5126,"count":3,"type":"MAT4"}},
                {{"bufferView":4,"componentType":5126,"count":2,"type":"SCALAR"}},
                {{"bufferView":5,"componentType":5126,"count":2,"type":"VEC4"}},
                {{"bufferView":6,"componentType":5126,"count":2,"type":"VEC3"}},
                {{"bufferView":7,"componentType":5126,"count":2,"type":"VEC3"}}],
                "bufferViews":[{{"buffer":0,"byteLength":72}},{{"buffer":0,"byteOffset":72,"byteLength":48}},
                {{"buffer":0,"byteOffset":120,"byteLength":24}},{{"buffer":0,"byteOffset":144,"byteLength":192}},
                {{"buffer":0,"byteOffset":336,"byteLength":8}},{{"buffer":0,"byteOffset":344,"byteLength":32}},
                {{"buffer":0,"byteOffset":376,"byteLength":24}},{{"buffer":0,"byteOffset":400,"byteLength":24}}],
                "buffers":[{{"byteLength":424,"uri":"b.bin"}}]}}"#
            );
            Json::parse(&text).unwrap();
            text
        };
        let points: [[f32; 3]; 6] =
            [[0.1, 0.0, 1.0], [0.3, 0.2, 1.1], [0.0, 0.4, 0.9], [0.2, 0.7, 1.0], [0.1, 0.9, 0.7], [-0.2, 0.5, 0.6]];
        let joints: [[u16; 4]; 6] = [[1, 0, 0, 0], [1, 2, 0, 0], [2, 1, 0, 0], [2, 0, 0, 0], [0, 2, 0, 0], [0, 0, 0, 0]];
        let parts: [[u8; 4]; 6] = [[255, 0, 0, 0], [204, 51, 0, 0], [153, 102, 0, 0], [255, 0, 0, 0], [153, 102, 0, 0], [255, 0, 0, 0]];
        let half = std::f32::consts::FRAC_1_SQRT_2;
        let turns: [[f32; 4]; 2] = [[0.38268343, 0.0, 0.0, 0.923_879_5], [0.0, half, 0.0, half]];
        let moves: [[f32; 3]; 2] = [[0.0, 0.0, 100.0], [50.0, 10.0, 120.0]];
        let growth: [[f32; 3]; 2] = [[1.0; 3], [2.0, 1.0, 1.0]];

        // La malla se unió a los huesos en otra postura que la del archivo.
        let quarter = |a: Affine| then(&a, &Affine::rotation(vec3(0.0, 0.0, 0.3)));
        for bound_elsewhere in [false, true] {
            let root = Json::parse(&text("", "")).unwrap();
            let nodes = root.get("nodes").list();
            let local = |n: usize| Local::read(&nodes[n]).matrix();
            // La malla está en metros, y los huesos, en centímetros.
            let scaled = Affine { x: vec3(0.01, 0.0, 0.0), y: vec3(0.0, 0.01, 0.0), z: vec3(0.0, 0.0, 0.01), t: Vec3::ZERO };
            let hip = then(&scaled, &local(1));
            let knee = then(&hip, &then(&local(2), &if bound_elsewhere { quarter(local(3)) } else { local(3) }));
            let foot = then(&knee, &local(4));
            let binds = [foot, hip, knee].map(|m| m.inverse().unwrap());

            let mut data: Vec<u8> = points.as_flattened().iter().flat_map(|v| v.to_le_bytes()).collect();
            data.extend(joints.as_flattened().iter().flat_map(|v| v.to_le_bytes()));
            data.extend(parts.as_flattened());
            for b in &binds {
                for (c, last) in [(b.x, 0.0), (b.y, 0.0), (b.z, 0.0), (b.t, 1.0f32)] {
                    data.extend([c.x, c.y, c.z, last].iter().flat_map(|v| v.to_le_bytes()));
                }
            }
            data.extend([0.0f32, 1.0].iter().flat_map(|v| v.to_le_bytes()));
            data.extend(turns.as_flattened().iter().flat_map(|v| v.to_le_bytes()));
            data.extend(moves.as_flattened().iter().flat_map(|v| v.to_le_bytes()));
            data.extend(growth.as_flattened().iter().flat_map(|v| v.to_le_bytes()));
            let open = |_: &str| Ok(data.clone());

            let back = read(text("", "").as_bytes(), "x", &open).unwrap();
            assert!(back.warnings.is_empty(), "{:?}", back.warnings);
            let mut scene = back.scene;
            let names: Vec<_> = scene.objects[0].bones().iter().map(|b| (b.name.to_string(), b.parent())).collect();
            let wanted = [("Cadera", None), ("Rodilla", Some(0)), ("Pie", Some(1))].map(|(n, p)| (n.to_string(), p));
            assert_eq!(names, wanted);
            assert!(close(scene.objects[0].bones()[1].tail, scene.objects[0].bones()[2].head, 1e-6));
            let last = scene.timeline.end;
            assert_eq!((scene.timeline.fps, last), (24, 24));
            for frame in [0, 7, 24] {
                scene.pose(frame as f32);
                // Lo que manda la norma, con los nodos tal cual.
                let t = frame as f32 / 24.0;
                let channel = |path: &str, values: Vec<[f32; 4]>| {
                    Channel { node: 0, path: path.into(), times: vec![0.0, 1.0], values, hold: false }.at(t)
                };
                let (mut one, mut three) = (Local::read(&nodes[1]), Local::read(&nodes[3]));
                three.set("rotation", channel("rotation", turns.to_vec()));
                one.set("translation", channel("translation", moves.map(|[x, y, z]| [x, y, z, 0.0]).to_vec()));
                let hip = then(&local(0), &one.matrix());
                let knee = then(&hip, &then(&local(2), &three.matrix()));
                let all = [then(&knee, &local(4)), hip, knee];
                let found = places(&scene);
                for v in 0..6 {
                    let mut p = Vec3::ZERO;
                    for k in 0..4 {
                        let j = joints[v][k] as usize;
                        p += then(&all[j], &binds[j]).point(Vec3::from_array(points[v])) * (parts[v][k] as f32 / 255.0);
                    }
                    assert!(close(p, found[v], 1e-3), "{bound_elsewhere} {frame} {v}: {p:?} {:?}", found[v]);
                }
            }
            // Si un hueso cambia de tamaño se lee igual, y se avisa.
            let grows = text("", r#",{"sampler":2,"target":{"node":3,"path":"scale"}}"#);
            let back = read(grows.as_bytes(), "x", &open).unwrap();
            assert!(back.warnings.len() == 1 && back.scene.objects[0].bones().len() == 3, "{:?}", back.warnings);
            // Un hueso aplastado no impide leer la malla.
            let flat = text(r#","scale":[0,1,1]"#, "");
            let back = read(flat.as_bytes(), "x", &open).unwrap();
            assert_eq!((back.scene.objects.len(), back.warnings.len()), (1, 1));
        }
    }

    #[test]
    fn damaged_skeletons_never_panic() {
        let good = glb(&figure()).unwrap();
        // Lo que describe los huesos está en el texto; de los datos bastan muestras.
        let text = 20 + u32::from_le_bytes(good[12..16].try_into().unwrap()) as usize;
        let spots = (0..text).step_by(5).chain((text..good.len()).step_by(1201));
        for (n, i) in spots.enumerate() {
            let mut bad = good.clone();
            bad[i] ^= [0x01, 0x02, 0x08, 0x10, 0x80][n % 5];
            if let Ok(mut back) = read(&bad, "x", &nothing) {
                back.scene.pose(5.0);
                _ = back.scene.objects.iter_mut().map(|o| Shared::make_mut(o).weights().map(|w| w.len())).count();
            }
        }
    }
}
