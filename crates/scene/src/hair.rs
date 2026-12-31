//! Pelo de los objetos. El documento solo guarda cómo es: la malla se hace al verlo, como
//! un objeto más al final de la escena, con su propio material.

use crate::link::Same;
use crate::store::{Guides, NONE, Points, Strands};
use crate::{Material, Object, ObjectId, Scene, Shared, Transform};
use edilpir_geometry::{Mesh, Modifiers};
pub use edilpir_kernels::hair::Hair;
use edilpir_kernels::hair::{Dab, Guide, Plan, Trail};
use edilpir_kernels::swarm::Place;
use edilpir_kernels::shader::Node;
use edilpir_math::{Vec3, vec3};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

/// Lo que distingue el número del pelo del de su dueño. Es mayor que todos los demás,
/// para que la lista siga en orden.
const MARK: u32 = 1 << 31;

/// Lo mismo para las partículas, que van antes que el pelo.
const CLOUD: u32 = 1 << 30;

/// Y para las copias.
const COPY: u32 = 1 << 29;

impl ObjectId {
    /// El de las copias que se ven de este.
    pub fn copy(self) -> ObjectId {
        ObjectId(self.0 | COPY)
    }

    /// El del objeto que se ve como pelo de este.
    pub fn hair(self) -> ObjectId {
        ObjectId(self.0 | MARK)
    }

    /// El del objeto que se ve como partículas de este.
    pub fn cloud(self) -> ObjectId {
        ObjectId(self.0 | CLOUD)
    }

    /// El objeto del que sale lo que se ve con este número.
    pub fn owner(self) -> ObjectId {
        ObjectId(self.0 & !(MARK | CLOUD | COPY))
    }
}

/// Sumar cero junta los dos ceros con signo.
fn key(p: Vec3) -> [u32; 3] {
    (p + Vec3::ZERO).to_array().map(f32::to_bits)
}

/// Los vértices de una malla que están en unos puntos. Si ha cambiado, los más cercanos.
pub(crate) fn nearest(points: &[Vec3], mesh: &Mesh) -> Vec<u32> {
    if points.is_empty() {
        return Vec::new();
    }
    let mut left: HashSet<[u32; 3]> = points.iter().map(|&p| key(p)).collect();
    let all = mesh.positions();
    let mut found: Vec<u32> = (0..all.len() as u32).filter(|&i| left.contains(&key(all[i as usize]))).collect();
    found.iter().for_each(|&i| _ = left.remove(&key(all[i as usize])));
    if !left.is_empty()
        && let Some((low, high)) = mesh.bounds()
    {
        let near = (high - low).length() * 0.05;
        // Buscarlos uno a uno: suelen ser pocos los que se han movido.
        for p in points.iter().filter(|p| left.contains(&key(**p))).take(1000) {
            let distance = |i: u32| (all[i as usize] - *p).length();
            let best = (0..all.len() as u32).min_by(|&a, &b| distance(a).total_cmp(&distance(b)));
            found.extend(best.filter(|&i| distance(i) <= near));
        }
        found.sort_unstable();
        found.dedup();
    }
    found
}

/// Por triángulo, si es de una cara con todas sus esquinas en `points`.
fn covered(mesh: &Mesh, points: &[Vec3]) -> Vec<bool> {
    let mut chosen = vec![false; mesh.positions().len()];
    nearest(points, mesh).into_iter().for_each(|v| chosen[v as usize] = true);
    let whole = |corners: &[u32]| corners.iter().all(|&v| chosen[v as usize]);
    match mesh.polygons() {
        None => mesh.triangles().iter().map(|t| whole(t)).collect(),
        Some(faces) => faces.iter().flat_map(|f| std::iter::repeat_n(whole(f), f.len() - 2)).collect(),
    }
}

impl Object {
    pub fn hair(&self) -> Option<&Hair> {
        self.hair.first()
    }

    pub fn set_hair(&mut self, hair: Option<Hair>) {
        self.hair = hair.map_or_else(Strands::default, |h| Strands::from(&[h.clean()][..]));
        if self.hair.is_empty() {
            (self.scalp, self.combed) = (Points::default(), Guides::default());
        }
    }

    /// Un pelo que le quede bien por su tamaño.
    pub fn fitting_hair(&self) -> Hair {
        let size = self.mesh.bounds().map_or(1.0, |(a, b)| (b - a).length()).max(1e-3);
        Hair {
            count: 8000,
            steps: 6,
            length: size * 0.12,
            width: size * 0.0016,
            mess: 0.3,
            fall: 0.3,
            curl: 0.0,
            turns: 3.0,
            clump: 0.3,
            root: [0.06, 0.025, 0.01],
            tip: [0.35, 0.17, 0.07],
            vary: 0.3,
            rough: 0.35,
            sway: 0.4,
        }
    }

    /// Vértices de la malla en reposo entre los que crece; si no hay, crece en toda.
    pub fn scalp(&self) -> &[Vec3] {
        &self.scalp
    }

    pub fn set_scalp(&mut self, points: &[Vec3]) {
        self.scalp = Points::from(points);
        if self.is_combed() {
            // Las guías van donde está el pelo; lo peinado se queda como estaba.
            self.combed = self.guides()[..].into();
        }
    }

    pub fn is_combed(&self) -> bool {
        !self.combed.is_empty()
    }

    /// Vuelve a salir hacia fuera y con su largo.
    pub fn uncomb(&mut self) {
        self.combed = Guides::default();
    }

    /// La malla en reposo, con los modificadores.
    pub(crate) fn rest(&self) -> Arc<Mesh> {
        match self.modifiers.is_active() {
            false => self.base.clone(),
            true if self.shown.is_empty() => self.mesh.clone(),
            true => self.base.modified(&self.modifiers).map_or_else(|_| self.mesh.clone(), Arc::new),
        }
    }

    /// Guías nuevas por donde sale el pelo, peinadas como las que hay.
    fn guides(&self) -> Vec<Guide> {
        let rest = self.rest();
        let sample = Hair { count: GUIDES, steps: 1, ..self.fitting_hair() };
        let plan = rest.plan_hair(&sample, self.hairy(&rest, self.modifiers.is_active()).as_deref());
        rest.hair_guides(&plan, &self.combed)
    }

    /// Da unos toques al peinado. Devuelve si ha cambiado.
    pub fn comb(&mut self, dabs: &[Dab]) -> bool {
        if self.hair.is_empty() || dabs.is_empty() {
            return false;
        }
        let mut guides = if self.is_combed() { self.combed.to_vec() } else { self.guides() };
        let changed = dabs.iter().fold(false, |changed, d| d.touch(&mut guides) | changed);
        if changed {
            self.combed = guides[..].into();
        }
        changed
    }

    /// Por triángulo de `rest`, si le sale pelo. `None` si es en todos.
    fn hairy(&self, rest: &Arc<Mesh>, modified: bool) -> Option<Vec<bool>> {
        if self.scalp.is_empty() {
            return None;
        }
        if !modified {
            return Some(covered(rest, &self.scalp));
        }
        // Los modificadores llevan las UV de cada cara a las que salen de ella: con una
        // marca en lugar de las UV, se sabe de cuál es cada triángulo.
        let marks = covered(&self.base, &self.scalp).into_iter().map(|on| [[on as u32 as f32, 0.0]; 3]).collect();
        let marked = Mesh::clone(&self.base).with_uvs(marks).and_then(|m| m.modified(&self.modifiers)).ok()?;
        let on = |t: &[[f32; 2]; 3]| t[0][0] + t[1][0] + t[2][0] > 1.5;
        marked.uvs().filter(|u| u.len() == rest.triangles().len()).map(|u| u.iter().map(on).collect())
    }
}

/// Guías de un objeto, más o menos: una cada pocos pelos, tenga la malla que tenga.
const GUIDES: u32 = 2000;

/// Los colores del pelo: de la raíz a la punta, más claro o más oscuro en cada uno.
fn nodes(hair: &Hair) -> [Node; 6] {
    let node = |op, mode, links: &[u32], values: &[f32]| {
        let mut node = Node { op, mode, links: [NONE; 6], values: [0.0; 12], at: [0.0; 2] };
        node.links[..links.len()].copy_from_slice(links);
        node.values[..values.len()].copy_from_slice(values);
        node
    };
    const OUTPUT: u32 = 0;
    const PLACE: u32 = 3;
    const RAMP: u32 = 9;
    const MIX: u32 = 10;
    // Un número es la luminancia de los tres: se deja solo U o V con su peso.
    let only = |x: f32, y: f32| node(PLACE, 0, &[], &[0.0, 0.0, 0.0, 0.0, 0.0, 0.0, x, y, 0.0]);
    let ramp = |from, a: [f32; 3], b: [f32; 3]| {
        node(RAMP, 1, &[from], &[0.0, 0.0, 1.0, a[0], a[1], a[2], b[0], b[1], b[2]])
    };
    let (dark, light) = (1.0 - 0.8 * hair.vary, 1.0 + 0.8 * hair.vary);
    let mut out = node(OUTPUT, 0, &[4], &[]);
    out.links[1..].fill(NONE);
    [
        only(0.0, 1.0 / 0.7152),
        ramp(0, hair.root, hair.tip),
        only(1.0 / 0.2126, 0.0),
        ramp(2, [dark; 3], [light; 3]),
        node(MIX, 1, &[1, 3], &[0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0]),
        out,
    ]
}

/// Dónde sale el pelo de un objeto. Vale mientras no cambie su forma en reposo.
struct Field {
    base: Same,
    modifiers: Modifiers,
    scalp: Points,
    count: u32,
    steps: u32,
    rest: Same,
    /// Si `rest` es la que se ve, cortada por otros objetos.
    cut: bool,
    plan: Plan,
}

/// Desde dónde se mira y cuánto mide un píxel a un metro. Con esto, los pelos que se verían
/// más finos que un píxel se hacen más gruesos, y en proporción se hacen menos.
#[derive(Clone, Copy, Debug)]
pub struct Sight {
    pub eye: Vec3,
    pub pixel: f32,
}

impl Sight {
    /// Cuántas veces más grueso hay que hacer el pelo de un objeto. Va a saltos, para no
    /// rehacerlo con cada movimiento.
    fn growth(&self, object: &Object, hair: &Hair) -> f32 {
        let m = object.transform.matrix();
        let Some((low, high)) = object.mesh.bounds() else { return 1.0 };
        let radius = (m.point(high) - m.point(low)).length() * 0.5;
        let distance = ((m.point((low + high) * 0.5) - self.eye).length() - radius).max(radius * 0.1);
        // Lo que mide un pelo en el mundo, si no se estira más por un lado que por otro.
        let scale = (m.x.length() * m.y.length() * m.z.length()).cbrt();
        let wanted = 1.8 * self.pixel * distance / (hair.width * scale).max(1e-9);
        if wanted > 1.0 { 1.5f32.powf((wanted.ln() / 1.5f32.ln()).ceil().min(30.0)) } else { 1.0 }
    }
}

/// Pelos que quedan siempre, por lejos que esté.
const FEWEST: usize = 400;

/// Por dónde ha ido un objeto, para el vaivén de su pelo.
#[derive(Default, PartialEq)]
struct Swing {
    places: Vec<Place>,
    wind: Vec3,
    time: f32,
}

/// Segundos entre un sitio y otro de `Swing`, y lo más atrás que se mira.
const APART: f32 = 1.0 / 60.0;
const MEMORY: f32 = 6.0;

impl Swing {
    fn new(object: &Object, hair: &Hair, scene: &Scene, frame: f32) -> Swing {
        if hair.sway == 0.0 {
            return Swing::default();
        }
        let (fps, wind) = (scene.timeline.fps.max(1) as f32, scene.world.wind_velocity());
        let count = (MEMORY / APART) as usize;
        // Al que depende de otro lo mueven también las claves de ese otro.
        let path = scene.path(object, frame, -APART * fps, count);
        let at = |i: usize| match &path {
            Some(path) => Some(path[i]),
            None => object.motion.at(frame - i as f32 * APART * fps).map(Transform::from_values),
        };
        let now = crate::swarm::place(&object.transform);
        let like = |t: Transform| {
            let gap = |a: &[f32; 3], b: &[f32; 3]| a.iter().zip(b).any(|(a, b)| (a - b).abs() > 1e-4 * (1.0 + a.abs()));
            !crate::swarm::place(&t).iter().zip(&now).any(|(a, b)| gap(a, b))
        };
        // Si no está donde dicen sus claves, lo lleva la física o la mano: de eso no se
        // sabe lo anterior.
        let mut places = vec![now];
        if (path.is_some() || object.motion.keys().nth(1).is_some()) && at(0).is_some_and(like) {
            places.extend((1..count).filter_map(at).map(|t| crate::swarm::place(&t)));
            if places.iter().all(|p| *p == places[1]) {
                places.truncate(1);
            }
        }
        if wind == Vec3::ZERO && places.len() == 1 {
            return Swing::default();
        }
        // Quieto y sin aire, el momento da igual.
        Swing { places, wind, time: if wind == Vec3::ZERO { 0.0 } else { frame / fps } }
    }
}

struct Grown {
    swing: Swing,
    field: Field,
    growth: f32,
    mesh: Same,
    hair: Hair,
    combed: Guides,
    down: Vec3,
    result: Arc<Mesh>,
}

/// Pelo ya hecho, que sirve mientras no cambie nada de lo que depende.
#[derive(Default)]
pub(crate) struct Locks {
    pub sight: Option<Sight>,
    /// El que se ve.
    pub frame: f32,
    grown: HashMap<ObjectId, Grown>,
}

impl Locks {
    /// Añade a la escena el pelo de los objetos que se ven, salvo el de `shaping`.
    pub fn grow(&mut self, scene: &mut Scene, shaping: Option<ObjectId>) {
        let mut old = std::mem::take(&mut self.grown);
        let mut made = Vec::new();
        for object in &scene.objects {
            if object.hair.is_empty() || object.hidden || shaping == Some(object.id) {
                continue;
            }
            if let Some(grown) = grow(object, scene, (self.sight, self.frame), old.remove(&object.id)) {
                made.push(dress(object, &grown));
                self.grown.insert(object.id, grown);
            }
        }
        made.into_iter().for_each(|o| scene.objects.push(o));
    }
}

fn grow(object: &Object, scene: &Scene, (sight, frame): (Option<Sight>, f32), known: Option<Grown>) -> Option<Grown> {
    let gravity = scene.world.gravity;
    let (hair, mesh, modifiers) = (*object.hair()?, &object.mesh, object.modifiers);
    // Hacia dónde cae, en los ejes del objeto.
    let pull = if hair.fall == 0.0 || gravity == 0.0 { 0.0 } else { -gravity.signum() };
    let down = object.transform.matrix().inverse()?.vector(vec3(0.0, pull, 0.0)).normalized();
    let growth = sight.map_or(1.0, |s| s.growth(object, &hair));
    let swing = Swing::new(object, &hair, scene, frame);
    let known = match known {
        Some(k) if k.growth == growth && k.mesh.is(mesh) && k.hair == hair && k.combed[..] == object.combed[..] && k.down == down && k.swing == swing && k.field.is_for(object) => return Some(k),
        Some(k) if k.field.is_for(object) && (k.hair.count, k.hair.steps) == (hair.count, hair.steps) => Some(k.field),
        _ => None,
    };
    let field = match known.filter(|f| if f.cut { f.rest.is(mesh) } else { f.rest.0.triangles().len() == mesh.triangles().len() }) {
        Some(field) => field,
        None => {
            let modified = modifiers.is_active();
            let rest = object.rest();
            // Una pieza sin aplicar cambia los triángulos: entonces solo vale la que se ve.
            let whole = rest.triangles().len() == mesh.triangles().len();
            let rest = if whole { rest } else { mesh.clone() };
            let allowed = object.hairy(&rest, modified && whole);
            let plan = rest.plan_hair(&hair, allowed.as_deref());
            Field {
                base: Same(object.base.clone()),
                modifiers,
                scalp: object.scalp.clone(),
                count: hair.count,
                steps: hair.steps,
                rest: Same(rest),
                cut: !whole,
                plan,
            }
        }
    };
    if field.plan.count() == 0 {
        return None;
    }
    // Falla solo si algo se va al infinito, y entonces no se ve.
    let stride = (growth as usize).min(field.plan.count() / FEWEST).max(1);
    let thick = Hair { width: hair.width * growth, ..hair };
    let trail = Trail { places: &swing.places, apart: APART, wind: swing.wind.to_array(), time: swing.time };
    let trail = if swing.places.is_empty() { Trail::STILL } else { trail };
    let result = Arc::new(mesh.hair((&thick, &object.combed), (&field.plan, stride), &field.rest.0, down, &trail).ok()?);
    Some(Grown { swing, field, growth, mesh: Same(mesh.clone()), hair, combed: object.combed.clone(), down, result })
}

impl Field {
    fn is_for(&self, o: &Object) -> bool {
        self.base.is(&o.base)
            && self.modifiers == o.modifiers
            && self.scalp[..] == o.scalp[..]
            && o.hair().is_some_and(|h| (h.count, h.steps) == (self.count, self.steps))
    }
}

/// El objeto que se ve como pelo de otro.
fn dress(owner: &Object, grown: &Grown) -> Shared {
    let mut object = Object::new(grown.result.clone(), true);
    object.id = owner.id.hair();
    object.name = owner.name.clone();
    object.transform = owner.transform;
    object.motion = owner.motion.clone();
    let mean = [0, 1, 2].map(|i| (grown.hair.root[i] + grown.hair.tip[i]) * 0.5);
    object.material = Material { color: mean, roughness: grown.hair.rough, mapped: true, ..Material::default() };
    object.nodes = nodes(&grown.hair)[..].into();
    Shared::new(object)
}

impl Scene {
    /// Convierte el pelo en objetos normales, para programas que no lo conocen.
    pub(crate) fn bake_hair(&mut self) {
        let from = self.objects.len();
        Locks::default().grow(self, None);
        let mut next = self.next_id;
        for object in self.objects.iter_mut().skip(from) {
            let object = Shared::make_mut(object);
            object.id = ObjectId(next);
            object.name = format!("{} pelo", &*object.name)[..].into();
            next += 1;
        }
        self.next_id = next;
        for object in self.objects.iter_mut().filter(|o| !o.hair.is_empty()) {
            Shared::make_mut(object).set_hair(None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Linked, load, save};
    use edilpir_geometry::{Solid, cube, plane, sphere};
    use edilpir_kernels::hair::Comb;

    fn hairy(mesh: Mesh) -> Scene {
        let mut scene = Scene::default();
        let o = scene.add("Bola", Arc::new(mesh), true);
        let hair = Hair { count: 500, steps: 3, fall: 0.0, mess: 0.0, clump: 0.0, ..o.fitting_hair() };
        o.set_hair(Some(hair));
        scene
    }

    fn seen(scene: &Scene, linked: &mut Linked) -> Scene {
        let mut shown = scene.clone();
        linked.resolve(&mut shown, None);
        shown
    }

    /// Dónde nace cada pelo de tres tramos.
    fn roots(shown: &Scene) -> Vec<Vec3> {
        let points = shown.objects.last().unwrap().mesh.positions();
        points.chunks(10).map(|c| (c[0] + c[1] + c[2]) * (1.0 / 3.0)).collect()
    }

    #[test]
    fn hair_lags_behind_its_object_and_follows_the_wind() {
        let (mut scene, id) = (hairy(sphere(1.0, 32, 16)), ObjectId(0));
        let id = scene.objects.first().map_or(id, |o| o.id);
        let tips = |scene: &Scene, linked: &mut Linked, frame: f32| {
            let mut shown = scene.clone();
            shown.place(frame);
            linked.go_to(frame);
            linked.resolve(&mut shown, None);
            let mesh = shown.objects.last().unwrap().mesh.clone();
            let points: Vec<Vec3> = mesh.positions().chunks(10).map(|c| c[9]).collect();
            (points.iter().fold(Vec3::ZERO, |a, &b| a + b) * (1.0 / points.len() as f32), mesh)
        };
        let mut linked = Linked::default();
        let (still, first) = tips(&scene, &mut linked, 0.0);
        // Quieto, pasar de fotograma no obliga a rehacerlo.
        assert!(Arc::ptr_eq(&first, &tips(&scene, &mut linked, 20.0).1));
        let key = |x: f32| Transform { position: vec3(x, 0.0, 0.0), ..Transform::default() }.to_values();
        let o = scene.get_mut(id).unwrap();
        o.motion.set(0, key(0.0));
        o.motion.set(24, key(5.0));
        let late = tips(&scene, &mut linked, 12.0).0 - still;
        assert!(late.x < -0.02 && late.y.abs() < 0.02, "{late:?}");
        // Un fotograma visto de golpe es igual que llegando a él, y al rato se para.
        assert_eq!(late, tips(&scene, &mut Linked::default(), 12.0).0 - still);
        assert!((tips(&scene, &mut linked, 24.0 * 12.0).0 - still).length() < 1e-3);
        // Movido a mano, no se sabe por dónde ha ido.
        let mut held = scene.clone();
        held.place(12.0);
        held.get_mut(id).unwrap().transform.position.y = 3.0;
        linked.go_to(12.0);
        linked.resolve(&mut held, None);
        assert_eq!(held.objects[1].mesh.positions(), first.positions());
        scene.world.wind = 6.0;
        let blown = tips(&scene, &mut linked, 24.0 * 12.0).0 - still;
        assert!(blown.dot(scene.world.wind_velocity()) > 0.1, "{blown:?}");
        let calm = Hair { sway: 0.0, ..*scene.objects[0].hair().unwrap() };
        scene.get_mut(id).unwrap().set_hair(Some(calm));
        assert_eq!(tips(&scene, &mut linked, 12.0).0, still);
    }

    #[test]
    fn hair_is_shown_reused_and_never_in_the_document() {
        let (mut scene, mut linked) = (hairy(sphere(1.0, 32, 16)), Linked::default());
        let shown = seen(&scene, &mut linked);
        assert!(scene.objects.len() == 1 && shown.objects.len() == 2);
        assert_eq!(shown.objects[1].id.owner(), scene.objects[0].id);
        assert!(roots(&shown).len() > 480 && roots(&shown).iter().all(|p| (p.length() - 1.0).abs() < 0.03));
        let mesh = |s: &Scene| s.objects[1].mesh.clone();
        assert!(Arc::ptr_eq(&mesh(&shown), &mesh(&seen(&scene, &mut linked))));
        // Sin peso, girarlo o moverlo no lo cambia; con él, girarlo sí y moverlo no.
        let id = scene.objects[0].id;
        scene.get_mut(id).unwrap().transform.rotation.x = 1.0;
        let turned = seen(&scene, &mut linked);
        assert!(Arc::ptr_eq(&mesh(&shown), &mesh(&turned)));
        assert_eq!(turned.objects[1].transform, scene.objects[0].transform);
        let heavy = Hair { fall: 0.5, ..*scene.objects[0].hair().unwrap() };
        scene.get_mut(id).unwrap().set_hair(Some(heavy));
        let fallen = seen(&scene, &mut linked);
        assert!(!Arc::ptr_eq(&mesh(&shown), &mesh(&fallen)));
        // Los que nacen en cada sitio no dependen del peinado.
        let same = roots(&shown).iter().zip(roots(&fallen)).all(|(a, b)| (*a - b).length() < 0.02);
        assert!(same);
        scene.get_mut(id).unwrap().transform.position.x = 3.0;
        assert!(Arc::ptr_eq(&mesh(&fallen), &mesh(&seen(&scene, &mut linked))));
        // Ni oculto ni mientras se modela.
        let mut shaping = scene.clone();
        linked.resolve(&mut shaping, Some(id));
        assert_eq!(shaping.objects.len(), 1);
        scene.get_mut(id).unwrap().hidden = true;
        assert_eq!(seen(&scene, &mut linked).objects.len(), 1);
    }

    #[test]
    fn it_grows_only_where_asked_even_through_modifiers() {
        let mut scene = hairy(cube(2.0));
        let id = scene.objects[0].id;
        let top: Vec<Vec3> = cube(2.0).positions().iter().copied().filter(|p| p.y > 0.0).collect();
        scene.get_mut(id).unwrap().set_scalp(&top);
        let shown = seen(&scene, &mut Linked::default());
        assert!(roots(&shown).len() > 480 && roots(&shown).iter().all(|p| (p.y - 1.0).abs() < 0.01));
        // Repetido y redondeado, solo en lo que sale de esa cara.
        let m = Modifiers { count: 3, offset: vec3(4.0, 0.0, 0.0), smooth: 1, ..Modifiers::default() };
        scene.get_mut(id).unwrap().set_modifiers(m).unwrap();
        let shown = seen(&scene, &mut Linked::default());
        let all = roots(&shown);
        assert!(all.len() > 450 && all.iter().all(|p| p.y > 0.4));
        assert!((0..3).all(|k| all.iter().filter(|p| (p.x - 4.0 * k as f32).abs() < 1.5).count() > 100));
        // Unos puntos que ya no están no dan pelo.
        scene.get_mut(id).unwrap().set_scalp(&[vec3(50.0, 0.0, 0.0)]);
        assert_eq!(seen(&scene, &mut Linked::default()).objects.len(), 1);
    }

    #[test]
    fn combing_follows_the_skin_and_survives_changes() {
        let mut scene = hairy(sphere(1.0, 32, 16));
        let id = scene.objects[0].id;
        let mut linked = Linked::default();
        let tips = |shown: &Scene| -> Vec<Vec3> {
            shown.objects.last().unwrap().mesh.positions().chunks(10).map(|c| c[9] - (c[0] + c[1] + c[2]) * (1.0 / 3.0)).collect()
        };
        let before = seen(&scene, &mut linked);
        let mut dab = Dab { center: [0.0, 0.0, 1.0], radius: 0.6, way: [0.0, -0.3, 0.0], amount: 1.0, kind: Comb::Lean };
        let mut old = scene.clone();
        assert!((0..6).all(|_| scene.get_mut(id).unwrap().comb(&[dab])));
        assert!(scene != old && scene.objects[0].combed.len() > 1900);
        let after = seen(&scene, &mut linked);
        let (roots, was, now) = (roots(&before), tips(&before), tips(&after));
        let fell = |i: &usize| now[*i].y < was[*i].y - 0.1;
        let front = (0..roots.len()).filter(|&i| roots[i].z > 0.95).collect::<Vec<_>>();
        let back = (0..roots.len()).filter(|&i| roots[i].z < 0.5).collect::<Vec<_>>();
        assert!(front.len() > 5 && front.iter().all(fell) && !back.iter().any(fell));
        // Cambiar dónde crece no lo despeina, y sin pelo no queda peinado.
        let object = scene.get_mut(id).unwrap();
        let upper: Vec<Vec3> = object.base().positions().iter().copied().filter(|p| p.z > 0.0).collect();
        object.set_scalp(&upper);
        let kept = object.combed.iter().filter(|g| g.at[2] > 0.95 && g.lean[1] < -1.0).count();
        assert!(kept > 20 && object.combed.iter().all(|g| g.at[2] > -0.05));
        dab.kind = Comb::Cut;
        (0..9).for_each(|_| _ = object.comb(&[dab]));
        assert!(object.combed.iter().any(|g| g.length == 0.0));
        seen(&scene, &mut linked);
        let path = std::env::temp_dir().join(format!("edilpir-peine-{}.edil", std::process::id()));
        save(&scene, &path).unwrap();
        assert!(load(&path).unwrap().objects[0].combed[..] == scene.objects[0].combed[..]);
        std::fs::remove_file(&path).unwrap();
        old.get_mut(id).unwrap().set_hair(None);
        assert!(!old.get_mut(id).unwrap().comb(&[dab]));
        scene.get_mut(id).unwrap().set_hair(None);
        assert!(!scene.objects[0].is_combed());
    }

    #[test]
    fn far_hair_is_thicker_and_fewer() {
        let mut scene = hairy(sphere(1.0, 32, 16));
        let id = scene.objects[0].id;
        let full = Hair { count: 20_000, width: 0.002, ..*scene.objects[0].hair().unwrap() };
        scene.get_mut(id).unwrap().set_hair(Some(full));
        let mut linked = Linked::default();
        let mut count = |sight| {
            linked.look_from(sight);
            seen(&scene, &mut linked).objects[1].mesh.triangles().len() / 15
        };
        let at = |x: f32| Some(Sight { eye: vec3(x, 0.0, 0.0), pixel: 0.001 });
        let (all, near, far, away) = (count(None), count(at(1.5)), count(at(10.0)), count(at(1e6)));
        assert!(all > 19_900 && near == all, "{all} {near}");
        assert!(far < all / 5 && far > all / 20 && (400..500).contains(&away), "{far} {away}");
    }

    #[test]
    fn it_follows_poses_and_cuts() {
        let mut scene = crate::rig::tests::scene();
        let id = scene.objects[0].id;
        let object = scene.get_mut(id).unwrap();
        object.set_hair(Some(Hair { count: 500, steps: 3, fall: 0.0, mess: 0.0, ..object.fitting_hair() }));
        let mut linked = Linked::default();
        let rest = roots(&seen(&scene, &mut linked));
        let turns: Vec<Vec3> = scene.objects[0].bones().iter().map(|_| vec3(0.0, 0.0, 0.5)).collect();
        scene.get_mut(id).unwrap().turn_bones(&turns, 0);
        let posed = roots(&seen(&scene, &mut linked));
        assert!(rest.len() == posed.len() && rest != posed);
        // Los mismos pelos si se calcula de nuevo desde la postura.
        assert_eq!(posed, roots(&seen(&scene, &mut Linked::default())));

        let mut scene = hairy(cube(2.0));
        let body = scene.objects[0].id;
        let hole = scene.add("Agujero", Arc::new(cube(1.0)), false);
        hole.transform.position = vec3(0.0, 1.0, 0.0);
        hole.set_link(Some((body, Solid::Subtract)));
        let shown = seen(&scene, &mut linked);
        let inside = |p: &Vec3| p.x.abs() < 0.45 && p.z.abs() < 0.45 && p.y > 0.9;
        assert!(shown.objects.len() == 3 && !roots(&shown).iter().any(inside));
        let flat = scene.flattened().unwrap();
        assert!(flat.objects.len() == 2 && flat.objects[1].hair().is_none() && flat.objects[1].nodes().is_empty());
        assert!(&*flat.objects[1].name == "Bola pelo" && flat.objects[1].id.0 < flat.next_id);
    }

    #[test]
    fn it_is_saved_and_bad_values_are_fixed() {
        let mut scene = hairy(plane(2.0));
        let o = scene.get_mut(ObjectId(scene.objects[0].id.0)).unwrap();
        o.set_scalp(&[vec3(1.0, 0.0, 1.0), Vec3::ZERO]);
        let path = std::env::temp_dir().join(format!("edilpir-pelo-{}.edil", std::process::id()));
        save(&scene, &path).unwrap();
        let back = load(&path).unwrap();
        std::fs::remove_file(&path).unwrap();
        let (a, b) = (&back.objects[0], &scene.objects[0]);
        assert!(a.hair() == b.hair() && a.scalp() == b.scalp() && a.scalp().len() == 2);
        // Cambiarlo cuenta como un cambio del documento.
        let mut other = scene.clone();
        Shared::make_mut(other.objects.iter_mut().next().unwrap()).set_hair(None);
        assert!(other != scene && other.objects[0].scalp().is_empty());
        let bad = Hair { count: u32::MAX, steps: 0, length: f32::NAN, width: -1.0, ..*scene.objects[0].hair().unwrap() };
        let good = bad.clean();
        assert!(good.steps == 1 && good.count < 2_000_000 && good.length == 0.0 && good.width == 0.0);
    }
}
