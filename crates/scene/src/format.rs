//! Proyectos `.edil`. El formato lo escribe y lo lee el núcleo en Zig
//! (`crates/kernels/native/project.zig`); aquí se pasa de la escena a listas planas
//! y al revés, y se guarda el archivo.

use crate::{
    Bone, Curves, Ease, Material, Maps, Object, ObjectId, Pattern, Scene, Shared, Side, Sky, Texture, Timeline, Track,
    Lens, Transform, World,
};
use crate::montage::{Clip, ClipKind};
use crate::sound::Sound;
use crate::store::Samples;
use edilpir_geometry::{Faces, Mesh, Modifiers};
use edilpir_kernels::files::{self, NONE, Project, Slope};
use edilpir_math::Vec3;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::Path;
use std::sync::Arc;

/// Guarda sin poner en riesgo el archivo anterior: escribe en uno temporal y lo
/// renombra cuando está completo.
pub fn save(scene: &Scene, path: &Path) -> Result<(), String> {
    let mut temporary = path.as_os_str().to_owned();
    temporary.push(".tmp");
    let write = || {
        let mut file = File::create(&temporary)?;
        file.write_all(&encode(scene))?;
        file.sync_all()?;
        drop(file);
        fs::rename(&temporary, path)
    };
    write().map_err(|e| {
        let _ = fs::remove_file(&temporary);
        format!("{}: {e}", path.display())
    })
}

/// Lo que escribiría `save`.
pub fn to_bytes(scene: &Scene) -> Vec<u8> {
    encode(scene)
}

/// Lo que ha dado `to_bytes`.
pub fn from_bytes(data: &[u8]) -> Result<Scene, String> {
    decode(data)
}

pub fn load(path: &Path) -> Result<Scene, String> {
    let data = fs::read(path).map_err(|e| format!("{}: {e}", path.display()))?;
    decode(&data).map_err(|e| format!("{}: {e}", path.display()))
}

const PATTERNS: [Pattern; 4] = [Pattern::Plain, Pattern::Checker, Pattern::Noise, Pattern::Image];

// ---------------------------------------------------------------- escritura

/// Claves con la forma que pide el formato.
#[derive(Default)]
struct Keys {
    frames: Vec<u32>,
    eases: Vec<u32>,
    values: Vec<f32>,
    slopes: Vec<Slope>,
}

impl Keys {
    fn new<const N: usize>(track: &Track<N>) -> Keys {
        let slope = |(frame, value, side, slope)| Slope { frame, value: value as u32, side: side as u32, slope };
        Keys {
            frames: track.frames().collect(),
            eases: track.keys().map(|k| k.2 as u32).collect(),
            values: track.keys().flat_map(|k| k.1).collect(),
            slopes: track.slopes().map(slope).collect(),
        }
    }

    fn view(&self) -> files::Track<'_> {
        files::Track {
            frames: self.frames[..].into(),
            eases: self.eases[..].into(),
            values: self.values[..].into(),
            slopes: self.slopes[..].into(),
        }
    }
}

/// Lista sin repetidos, en orden de primer uso.
struct Unique<'a, T> {
    list: Vec<&'a Arc<T>>,
    slots: HashMap<*const T, u32>,
}

impl<'a, T> Unique<'a, T> {
    fn new() -> Self {
        Unique { list: Vec::new(), slots: HashMap::new() }
    }

    fn slot(&mut self, item: &'a Arc<T>) -> u32 {
        *self.slots.entry(Arc::as_ptr(item)).or_insert_with(|| {
            self.list.push(item);
            self.list.len() as u32 - 1
        })
    }
}

pub(crate) fn encode(scene: &Scene) -> Vec<u8> {
    let (mut meshes, mut images) = (Unique::new(), Unique::new());
    let slots: Vec<(u32, u32)> = scene
        .objects
        .iter()
        .map(|o| (meshes.slot(o.base()), o.texture.as_ref().map_or(NONE, |t| images.slot(t))))
        .collect();
    let maps: Vec<[u32; 3]> = scene
        .objects
        .iter()
        .map(|o| o.maps.all().map(|m| m.as_ref().map_or(NONE, |t| images.slot(t))))
        .collect();
    let tints: Vec<Keys> = scene.objects.iter().map(|o| Keys::new(&o.tints)).collect();
    let motions: Vec<Keys> =
        scene.objects.iter().map(|o| Keys::new(&o.motion)).collect();
    let turns: Vec<Vec<Keys>> =
        scene.objects.iter().map(|o| o.bones().iter().map(|b| Keys::new(&b.track)).collect()).collect();
    let bones: Vec<Vec<files::Bone>> = scene
        .objects
        .iter()
        .zip(&turns)
        .map(|(o, turns)| {
            let all = o.bones().iter().zip(turns);
            all.map(|(b, keys)| files::Bone {
                name: b.name.as_bytes().into(),
                parent: b.parent().map_or(NONE, |p| p as u32),
                head: b.head.to_array(),
                tail: b.tail.to_array(),
                turn: b.turn.to_array(),
                track: keys.view(),
            })
            .collect()
        })
        .collect();
    let weights: Vec<_> = scene.objects.iter().map(|o| o.painted_weights().unwrap_or_default()).collect();
    let sizes: Vec<Vec<u32>> = meshes
        .list
        .iter()
        .map(|m| m.polygons().map_or(Vec::new(), |f| f.iter().map(|f| f.len() as u32).collect()))
        .collect();
    let meshes: Vec<files::Mesh> = meshes
        .list
        .iter()
        .zip(&sizes)
        .map(|(m, sizes)| files::Mesh {
            positions: Vec3::arrays(m.positions()).into(),
            triangles: m.triangles().into(),
            sizes: sizes[..].into(),
            corners: m.polygons().map_or(&[][..], |f| f.corners()).into(),
            uvs: m.uvs().unwrap_or(&[]).into(),
            has_polygons: m.polygons().is_some() as u32,
            has_uvs: m.uvs().is_some() as u32,
        })
        .collect();
    let images: Vec<files::Image> = images
        .list
        .iter()
        .map(|t| files::Image { name: t.name.as_bytes().into(), file: t.file[..].into() })
        .collect();
    let objects: Vec<files::Object> = scene
        .objects
        .iter()
        .enumerate()
        .map(|(i, o)| {
            let (m, own) = (&o.material, o.modifiers());
            files::Object {
                name: o.name.as_bytes().into(),
                motion: motions[i].view(),
                tints: tints[i].view(),
                bones: bones[i][..].into(),
                weights: weights[i][..].into(),
                id: o.id.0,
                mesh: slots[i].0,
                smooth: o.smooth as u32 | (o.hidden as u32) << 1,
                transform: o.transform.to_values(),
                color: m.color,
                surface: [m.metallic, m.roughness, m.emission],
                look: [m.glass, m.ior, m.pattern_scale],
                second: m.second,
                pattern: PATTERNS.iter().position(|p| *p == m.pattern).unwrap_or(0) as u32,
                image: slots[i].1,
                mirror: (0..3).map(|k| (own.mirror[k] as u32) << k).sum(),
                smoothing: own.smooth,
                count: own.count,
                offset: own.offset.to_array(),
                round: own.round,
                steps: own.steps,
                thick: own.thick,
                axis: own.axis,
                twist: own.twist,
                taper: own.taper,
                ring: own.ring,
                radius: own.radius,
                bend: own.bend,
                lean: own.lean,
                bumps: own.bumps,
                grain: own.grain,
                mapped: m.mapped as u32,
                maps: maps[i],
                relief: m.relief,
                physics: o.physics,
                pins: Vec3::arrays(o.pins()).into(),
                link: o.link.to_values(),
                parent: o.family.to_values().0,
                hold: o.family.to_values().1,
                role: o.role.to_values().0,
                role_axis: o.role.to_values().1,
                role_values: o.role.to_values().2,
                script: o.script.as_bytes().into(),
                nodes: o.nodes().into(),
                acts: o.acts().into(),
                hair: o.hair[..].into(),
                scalp: Vec3::arrays(o.scalp()).into(),
                combed: o.combed[..].into(),
                swarm: o.swarm[..].into(),
                clones: o.clones[..].into(),
                letters: o.letters[..].into(),
                curve: o.curve[..].into(),
                knots: o.knots[..].into(),
            }
        })
        .collect();
    let camera = Keys::new(&scene.timeline.camera);
    let weather = Keys::new(&scene.timeline.weather);
    let w = &scene.world;
    let sounds: Vec<files::Sound> = scene
        .timeline
        .sounds
        .iter()
        .filter(|s| !s.is_empty())
        .map(|s| files::Sound {
            name: s.name.as_bytes().into(),
            samples: s.samples[..].into(),
            channels: s.channels,
            rate: s.rate,
            start: s.start,
            volume: s.volume,
            cut: [s.skip, s.keep, s.rise, s.fall],
        })
        .collect();
    let moves: Vec<Keys> = scene.timeline.clips.iter().filter(|c| !c.is_empty()).map(|c| Keys::new(&c.keys)).collect();
    let clips: Vec<files::Clip> = scene
        .timeline
        .clips
        .iter()
        .filter(|c| !c.is_empty())
        .zip(&moves)
        .map(|(c, keys)| files::Clip {
            keys: keys.view(),
            name: c.name.as_bytes().into(),
            data: c.data[..].into(),
            kind: c.kind as u32,
            start: c.start,
            length: c.length,
            blend: c.blend,
            values: [
                c.skip, c.rise, c.fall, c.whole, c.opacity, c.at[0], c.at[1], c.size, c.zoom, c.key, c.color[0], c.color[1],
                c.color[2],
            ],
        })
        .collect();
    let steps = scene.timeline.steps();
    let kept: Vec<Keys> = scene.timeline.moves[..steps.len()].iter().map(Keys::new).collect();
    let kept: Vec<files::Track> = kept.iter().map(Keys::view).collect();
    files::write_project(&Project {
        meshes: meshes[..].into(),
        images: images[..].into(),
        objects: objects[..].into(),
        camera: camera.view(),
        weather: weather.view(),
        next_id: scene.next_id,
        end: scene.timeline.end,
        fps: scene.timeline.fps,
        air: (w.sky == Sky::Air) as u32,
        haze: w.haze,
        world: [w.sun_azimuth, w.sun_elevation, w.sun_strength, w.sky_strength],
        forces: [w.gravity, w.wind, w.wind_azimuth],
        lens: w.lens.to_array(),
        sounds: sounds[..].into(),
        clips: clips[..].into(),
        steps: steps.into(),
        moves: kept[..].into(),
    })
}

// ------------------------------------------------------------------ lectura

fn text(name: &[u8]) -> String {
    String::from_utf8_lossy(name).into_owned()
}

fn track<const N: usize>(t: &files::Track) -> Track<N> {
    const EASES: [Ease; 3] = [Ease::Smooth, Ease::Linear, Ease::Hold];
    let mut track = Track::default();
    for ((&frame, &ease), value) in t.frames.iter().zip(t.eases.iter()).zip(t.values.as_chunks::<N>().0) {
        track.set(frame, *value);
        track.set_ease(frame, EASES.get(ease as usize).copied().unwrap_or_default());
    }
    for s in t.slopes.iter() {
        let side = if s.side == 0 { Side::In } else { Side::Out };
        track.set_slope(s.frame, s.value as usize, side, Some(s.slope));
    }
    track
}

fn mesh(m: &files::Mesh) -> Result<Arc<Mesh>, String> {
    let positions = Vec3::list(&m.positions);
    let mut mesh = if m.has_polygons == 0 {
        Mesh::new(positions, m.triangles.to_vec())?
    } else {
        let mut faces = Faces::with_capacity(m.sizes.len(), m.corners.len());
        let mut rest = &m.corners[..];
        for &size in m.sizes.iter() {
            let (face, tail) = rest.split_at(size as usize);
            faces.push(face);
            rest = tail;
        }
        Mesh::from_faces(positions, faces)?
    };
    if m.has_uvs != 0 {
        mesh = mesh.with_uvs(m.uvs.to_vec())?;
    }
    Ok(Arc::new(mesh))
}

pub(crate) fn decode(data: &[u8]) -> Result<Scene, String> {
    files::read_project(data, build)?
}

fn build(p: &Project) -> Result<Scene, String> {
    let meshes = p.meshes.iter().map(mesh).collect::<Result<Vec<_>, _>>()?;
    let texture = |i: &files::Image| Texture::new(&text(&i.name), i.file.to_vec()).map(Arc::new);
    let textures = p.images.iter().map(texture).collect::<Result<Vec<_>, _>>()?;
    // Los índices ya están comprobados.
    let image = |i: u32| textures.get(i as usize).cloned();
    let mut reliefs: HashMap<u32, Arc<Texture>> = HashMap::new();
    let mut scene = Scene { next_id: p.next_id, ..Default::default() };
    // Los que coinciden en malla y modificadores comparten también el resultado.
    let mut done: Vec<Shared> = Vec::new();
    for o in p.objects.iter() {
        let relief = image(o.maps[0]).map(|t| reliefs.entry(o.maps[0]).or_insert_with(|| t.as_relief()).clone());
        let mut object = Object {
            id: ObjectId(o.id),
            name: text(&o.name)[..].into(),
            transform: Transform::from_values(o.transform),
            material: Material {
                color: o.color,
                metallic: o.surface[0],
                roughness: o.surface[1],
                emission: o.surface[2],
                glass: o.look[0],
                ior: o.look[1],
                pattern_scale: o.look[2],
                second: o.second,
                pattern: PATTERNS[o.pattern as usize],
                mapped: o.mapped != 0,
                relief: o.relief,
            },
            texture: image(o.image),
            maps: Maps { relief, roughness: image(o.maps[1]), metallic: image(o.maps[2]) },
            motion: track(&o.motion),
            tints: track(&o.tints),
            physics: o.physics,
            pins: Vec3::list(&o.pins)[..].into(),
            link: crate::Link::from_values(o.link),
            family: crate::family::Family::from_values(o.parent, o.hold),
            role: crate::Role::from_values((o.role, o.role_axis, o.role_values)),
            script: done.iter().find(|d| d.script.as_bytes() == &o.script[..]).map_or_else(|| text(&o.script)[..].into(), |d| d.script.clone()),
            nodes: o.nodes[..].into(),
            acts: o.acts[..].into(),
            hair: o.hair[..].into(),
            scalp: Vec3::list(&o.scalp)[..].into(),
            combed: o.combed[..].into(),
            swarm: o.swarm[..].into(),
            clones: o.clones[..].into(),
            letters: o.letters[..].into(),
            curve: o.curve[..].into(),
            knots: o.knots[..].into(),
            hidden: o.smooth & 2 != 0,
            ..Object::new(meshes[o.mesh as usize].clone(), o.smooth & 1 != 0)
        };
        let m = Modifiers {
            mirror: [0, 1, 2].map(|i| o.mirror >> i & 1 != 0),
            smooth: o.smoothing,
            count: o.count,
            offset: Vec3::from_array(o.offset),
            round: o.round,
            steps: o.steps,
            thick: o.thick,
            axis: o.axis,
            twist: o.twist,
            taper: o.taper,
            ring: o.ring,
            radius: o.radius,
            bend: o.bend,
            lean: o.lean,
            bumps: o.bumps,
            grain: o.grain,
        };
        let same = |t: &&Shared| *t.modifiers() == m && Arc::ptr_eq(t.base(), object.base());
        if let Some(twin) = done.iter().find(same) {
            (object.modifiers, object.mesh) = (m, twin.mesh.clone());
        } else {
            object.set_modifiers(m)?;
        }
        let mut object = Shared::new(object);
        if m.is_active() {
            // Antes de la postura, que ya no se comparte.
            done.push(object.clone());
        }
        if !o.bones.is_empty() {
            let bone = |b: &files::Bone| {
                let parent = (b.parent != NONE).then_some(b.parent as usize);
                let mut bone = Bone::new(&text(&b.name), parent, Vec3::from_array(b.head), Vec3::from_array(b.tail));
                (bone.turn, bone.track) = (Vec3::from_array(b.turn), track(&b.track));
                bone
            };
            let object = Shared::make_mut(&mut object);
            object.set_bones(o.bones.iter().map(bone).collect())?;
            if !o.weights.is_empty() {
                object.set_weights(Some(o.weights.to_vec()))?;
            }
        }
        scene.objects.push(object);
    }
    scene.timeline =
        Timeline { end: p.end, fps: p.fps, camera: track(&p.camera), weather: track(&p.weather), steps: p.steps[..].into(), ..Timeline::default() };
    for (to, t) in scene.timeline.moves.iter_mut().zip(p.moves.iter()) {
        *to = track(t);
    }
    for (to, s) in scene.timeline.sounds.iter_mut().zip(p.sounds.iter()) {
        let samples = Samples::from(&s.samples[..]);
        let [skip, keep, rise, fall] = s.cut;
        let name = text(&s.name)[..].into();
        *to = Sound { name, samples, channels: s.channels, rate: s.rate, start: s.start, volume: s.volume, skip, keep, rise, fall };
    }
    for (to, c) in scene.timeline.clips.iter_mut().zip(p.clips.iter()) {
        let [skip, rise, fall, whole, opacity, x, y, size, zoom, key, r, g, b] = c.values;
        *to = Clip {
            name: text(&c.name)[..].into(),
            data: c.data[..].into(),
            keys: track(&c.keys),
            kind: [ClipKind::Picture, ClipKind::Film, ClipKind::Title, ClipKind::Card][(c.kind as usize).clamp(1, 4) - 1],
            start: c.start,
            length: c.length,
            blend: c.blend,
            skip,
            rise,
            fall,
            whole,
            opacity,
            at: [x, y],
            size,
            zoom,
            key,
            color: [r, g, b],
        };
    }
    let [sun_azimuth, sun_elevation, sun_strength, sky_strength] = p.world;
    let sky = if p.air != 0 { Sky::Air } else { Sky::Plain };
    let [gravity, wind, wind_azimuth] = p.forces;
    let haze = p.haze;
    let lens = Lens::from_array(p.lens);
    scene.world =
        World { sun_azimuth, sun_elevation, sun_strength, sky_strength, sky, haze, gravity, wind, wind_azimuth, lens };
    Ok(scene)
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::{cube, torus};
    use edilpir_math::vec3;

    fn sample() -> Scene {
        let mut scene = Scene::default();
        let id = scene.add("Cubo ñ", Arc::new(cube(1.0)), false).id;
        scene.duplicate(id);
        let torus = scene.add("Toro", Arc::new(torus(1.0, 0.3, 8, 6)), true);
        torus.transform.position = vec3(1.0, 2.0, 3.0);
        torus.material.metallic = 1.0;
        let image = Texture::new("cuadro", crate::texture::tests::sample()).unwrap();
        torus.texture = Some(Arc::new(image));
        torus.material.pattern = Pattern::Image;
        (torus.material.glass, torus.material.ior) = (0.5, 1.3);
        let copy = torus.id;
        scene.duplicate(copy);
        let row = scene.objects[1].id;
        let m = Modifiers { mirror: [true, false, true], smooth: 1, count: 3, thick: 0.1, ring: 4, bend: 0.7, lean: 0.2, bumps: 0.05, ..Default::default() };
        scene.get_mut(row).unwrap().set_modifiers(m).unwrap();
        scene.duplicate(row);
        let mut mapped = edilpir_geometry::EditMesh::from(&cube(1.0));
        mapped.unwrap(&[0, 1, 2, 3, 4, 5], edilpir_geometry::Unwrap::Pieces);
        scene.add("Con UV", Arc::new(mapped.to_mesh().unwrap()), false).material.mapped = true;
        (scene.world.sky, scene.world.haze) = (Sky::Air, 2.0);
        scene.world.lens = Lens { aperture: 0.05, focus: 3.0, exposure: -1.0, contrast: 0.5, saturation: -0.5, warmth: 0.25, bloom: 0.75, vignette: 0.1 };
        scene.world.sun_strength = 9.0;
        (scene.world.wind, scene.world.wind_azimuth) = (4.0, 1.0);
        let cloth = Shared::make_mut(&mut scene.objects[0]);
        cloth.physics = crate::Physics { bounce: 0.25, ..crate::Physics::new(crate::PhysicsKind::Cloth) };
        let base = cloth.base().clone();
        cloth.set_pins(&base.positions()[..2]);
        scene.objects.last_mut().map(|o| Shared::make_mut(o).hidden = true).unwrap();
        scene.get_mut(copy).unwrap().set_link(Some((row, edilpir_geometry::Solid::Subtract)));
        scene.timeline.camera.set(7, [1.0, 2.0, 3.0, 4.0, 5.0, 6.0]);
        scene.timeline.camera.set_slope(7, 5, Side::In, Some(0.25));
        (scene.timeline.end, scene.timeline.fps) = (50, 30);
        let gray = crate::encode_png(2, 1, &[0x101010, 0x909090]);
        let gray = Arc::new(Texture::new("alturas", gray).unwrap());
        for i in [0, 2] {
            let o = Shared::make_mut(&mut scene.objects[i]);
            o.maps.relief = Some(gray.clone().as_relief());
            (o.maps.roughness, o.material.relief) = (Some(gray.clone()), 0.5);
            o.set_key(0);
            o.transform.position.x = 5.0;
            o.set_key(20);
            o.motion.set_ease(0, Ease::Linear);
            o.motion.set_slope(0, 8, Side::Out, Some(-1.5));
        }
        let mut root = Bone::new("Brazo", None, Vec3::ZERO, vec3(0.0, 1.0, 0.0));
        root.turn = vec3(0.0, 0.0, 0.5);
        let mut arm = Bone::new("Mano ñ", Some(0), Vec3::ZERO, vec3(0.0, 1.0, 0.0));
        arm.track.set(0, [0.0, 0.0, 0.7]);
        arm.track.set(9, [0.0, 1.0, 0.0]);
        arm.track.set_slope(9, 1, Side::In, Some(0.5));
        Shared::make_mut(&mut scene.objects[3]).set_bones(vec![root, arm]).unwrap();
        let hand = crate::WeightStroke { center: vec3(1.0, 0.0, 0.0), radius: 0.8, bone: 1, amount: 0.7, mode: crate::WeightMode::Add };
        assert!(Shared::make_mut(&mut scene.objects[3]).paint_weights(&[hand]));
        let node = |op, links, values: [f32; 4]| {
            let mut all = [0.0; 12];
            all[..4].copy_from_slice(&values);
            crate::Node { op, mode: 0, links, values: all, at: [1.0, 2.0] }
        };
        let end = [0, NONE, NONE, 0, NONE, NONE];
        let nodes = [node(4, [NONE; 6], [3.0, 2.0, 0.5, 0.0]), node(0, end, [0.1, 0.0, 0.0, 0.0])];
        Shared::make_mut(&mut scene.objects[1]).set_nodes(&nodes).unwrap();
        // Hacia delante o sin resultado no se pueden calcular.
        assert!(Shared::make_mut(&mut scene.objects[1]).set_nodes(&nodes[..1]).is_err());
        let blur = crate::Node { op: 13, mode: 2, ..nodes[0] };
        let last = crate::Node { op: 0, links: [0, NONE, NONE, NONE, NONE, NONE], ..nodes[1] };
        scene.timeline.set_steps(&[blur, last]).unwrap();
        assert!(scene.timeline.set_steps(&[blur]).is_err() && scene.timeline.steps().len() == 2);
        assert!(Shared::make_mut(&mut scene.objects[1]).set_nodes(&[nodes[1], nodes[0]]).is_err());
        scene.pose(0.0);
        scene
    }

    #[test]
    fn round_trip_keeps_everything_and_shares_meshes() {
        let scene = sample();
        let loaded = decode(&encode(&scene)).unwrap();
        assert_eq!(encode(&loaded), encode(&scene));
        assert_eq!(loaded.objects[0].mesh.face_count(), 6);
        let [plain, row, copy] = [0, 1, 4].map(|i| &loaded.objects[i]);
        assert!(Arc::ptr_eq(&plain.mesh, row.base()) && Arc::ptr_eq(&row.mesh, &copy.mesh));
        assert_eq!(row.modifiers(), scene.objects[1].modifiers());
        assert_eq!(row.mesh.positions(), scene.objects[1].mesh.positions());
        assert!(row.mesh.face_count() > 6 && !plain.modifiers().is_active());
        assert_eq!(loaded.objects[2].transform, scene.objects[2].transform);
        assert_eq!(loaded.objects[2].material, scene.objects[2].material);
        let images = [2, 3].map(|i| loaded.objects[i].texture.clone().unwrap());
        assert!(Arc::ptr_eq(&images[0], &images[1]) && images[0].name == "cuadro");
        assert_eq!(loaded.world, scene.world);
        assert_eq!((&loaded.timeline, &loaded.objects[2].motion), (&scene.timeline, &scene.objects[2].motion));
        let relief = |s: &Scene, i: usize| s.objects[i].maps.relief.clone().unwrap().levels[0].2.clone();
        assert!(relief(&loaded, 0) == relief(&scene, 0) && relief(&scene, 0)[0] != 0xFF101010);
        assert!(loaded.objects[0].physics == scene.objects[0].physics && loaded.objects[0].pins().len() == 2);
        let nodes = |s: &Scene| s.objects.iter().map(|o| o.nodes().to_vec()).collect::<Vec<_>>();
        assert!(nodes(&loaded) == nodes(&scene) && nodes(&scene)[1].len() == 2);
        assert!(row.average_color() == scene.objects[1].average_color() && row.average_color() != row.material.color);
        let flat = scene.flattened().unwrap();
        let baked = flat.get(row.id).unwrap();
        assert!(baked.nodes().is_empty() && baked.average_color() == row.average_color());
        assert_eq!(baked.material.roughness, row.average().roughness);
        let links = |s: &Scene| s.objects.iter().map(|o| o.link()).collect::<Vec<_>>();
        assert!(links(&loaded) == links(&scene) && links(&scene).iter().flatten().count() == 1);
        assert_eq!(loaded.objects[3].bones(), scene.objects[3].bones());
        assert!(loaded.objects[3].mesh.positions() == scene.objects[3].mesh.positions());
        assert!(loaded.objects[3].painted_weights() == scene.objects[3].painted_weights());
        assert!(loaded.objects[3].is_painted() && !loaded.objects[2].is_painted());
        assert!(loaded.objects[3].mesh.positions() != loaded.objects[2].mesh.positions());
        assert!(loaded.objects[5].material.mapped);
        assert_eq!(loaded.objects[5].mesh.uvs(), scene.objects[5].mesh.uvs());
    }

    #[test]
    fn any_damage_is_an_error_and_never_a_panic() {
        let good = encode(&sample());
        for cut in 0..good.len() {
            assert!(decode(&good[..cut]).is_err(), "corte en {cut}");
        }
        for i in 0..good.len() {
            let mut bad = good.clone();
            bad[i] ^= 0x41;
            assert!(decode(&bad).is_err(), "byte {i}");
        }
    }

    #[test]
    fn saving_replaces_the_file_and_leaves_no_temporary() {
        let folder = std::env::temp_dir().join(format!("edilpir-test-{}", std::process::id()));
        fs::create_dir_all(&folder).unwrap();
        let path = folder.join("escena.edil");
        save(&Scene::default(), &path).unwrap();
        save(&sample(), &path).unwrap();
        assert_eq!(load(&path).unwrap().objects.len(), 6);
        assert_eq!(fs::read_dir(&folder).unwrap().count(), 1);
        assert!(save(&sample(), &folder.join("no/existe.edil")).is_err());
        fs::remove_dir_all(&folder).unwrap();
    }

    #[test]
    fn version_1_is_still_readable() {
        let mut old = b"EDILPIR\0".to_vec();
        old.extend(1u32.to_le_bytes());
        let world: Vec<u8> = [0.1f32, 0.2, 7.0, 0.4].iter().flat_map(|v| v.to_le_bytes()).collect();
        for (tag, body) in [(b"MUND", &world[..]), (b"FIN ", &[])] {
            old.extend(tag);
            old.extend((body.len() as u64).to_le_bytes());
            old.extend(body);
            // En la versión 1 la suma no incluye la etiqueta.
            let step = |c: u32, _| if c & 1 != 0 { 0xEDB8_8320 ^ (c >> 1) } else { c >> 1 };
            let sum = !body.iter().fold(!0u32, |c, &b| (0..8).fold(c ^ b as u32, step));
            old.extend(sum.to_le_bytes());
        }
        assert_eq!(decode(&old).unwrap().world.sun_strength, 7.0);
    }
}
