//! El cuerpo del personaje: cómo mueve las piernas y los brazos al andar, y lo que le
//! hacen las telas y los líquidos.

use super::*;
use edilpir_kernels::gait::{Gait, Limb, Part, Step, learn};
use edilpir_kernels::walk::level;
use edilpir_scene::Object;

/// Lo que se hunde una tela bajo los pies, en partes de lo que mide.
const SAG: f32 = 0.12;

struct Piece {
    id: ObjectId,
    /// Cuál de los de antes lo lleva.
    parent: Option<usize>,
    limb: Limb,
}

/// Lo que se mueve del personaje.
#[derive(Default)]
pub(super) struct Body {
    gait: Gait,
    pieces: Vec<Piece>,
    bones: Vec<Limb>,
    /// Lo que miden las piernas; cero si no tiene.
    leg: f32,
    /// El último fotograma de sus huesos, si los tiene animados: eso es lo que hace al andar.
    clip: Option<u32>,
    at: f32,
}

/// Lo que dice el nombre de una parte, en español o en inglés.
fn hint(name: &str) -> u32 {
    let name = name.to_lowercase();
    let has = |all: &[&str]| all.iter().any(|w| name.starts_with(w));
    if has(&["pierna", "pata", "leg"]) {
        1
    } else if has(&["brazo", "arm"]) {
        2
    } else {
        0
    }
}

/// Un giro de una parte alrededor de su articulación.
fn turned(limb: &Limb, [x, z]: [f32; 2]) -> Affine {
    let pivot = Vec3::from_array(limb.pivot);
    let turn = Affine::rotation(vec3(x, 0.0, z));
    Affine { t: pivot - turn.vector(pivot), ..turn }
}

/// Mueve algo sin deformarlo.
fn carry(o: &mut Object, by: &Affine) {
    let own = Affine::rotation(o.transform.rotation);
    o.transform.position = by.point(o.transform.position);
    o.transform.rotation = (Affine { t: Vec3::ZERO, ..*by } * own).euler();
}

impl Body {
    /// Se fija en qué piernas y brazos tiene.
    pub fn new(scene: &Scene, base: &mut Scene, hero: ObjectId, feet: Vec3, height: f32) -> Body {
        let mut body = Body::default();
        let Some(o) = scene.get(hero) else { return body };
        let place = o.transform.matrix();
        let part = |head: Vec3, tail: Vec3, parent: Option<usize>, is_bone, hint| {
            let (head, tail) = (head - feet, tail - feet);
            let [a, b] = [head, tail].map(Vec3::to_array);
            let low = std::array::from_fn(|k| a[k].min(b[k]));
            let high = std::array::from_fn(|k| a[k].max(b[k]));
            Part { low, high, head: a, tail: b, parent: parent.map_or(u32::MAX, |p| p as u32), is_bone, hint }
        };
        let parts: Vec<Part> = o.bones().iter().map(|b| part(place.point(b.head), place.point(b.tail), b.parent(), true, 0)).collect();
        body.clip = o.bones().iter().flat_map(|b| b.track.frames()).max().filter(|&f| f > 0);
        let (bones, leg) = learn(&parts, height);
        (body.bones, body.leg) = (bones, leg);
        if !parts.is_empty()
            && let Some(o) = base.get_mut(hero)
        {
            // El reparto de la piel se calcula una vez, y no en cada imagen.
            o.weights();
        }
        // Los padres antes que los hijos.
        let mut parts = Vec::new();
        let mut last = vec![(hero, None)];
        while let Some((id, at)) = last.pop() {
            for child in scene.objects.iter().filter(|c| c.parent() == Some(id) && !c.hidden) {
                let Some((low, high)) = Scene::bounds([child]) else { continue };
                parts.push(part(low, high, at, false, hint(&child.name)));
                body.pieces.push(Piece { id: child.id, parent: at, limb: Limb::default() });
                last.push((child.id, Some(parts.len() - 1)));
            }
        }
        let (limbs, leg) = learn(&parts, height);
        body.pieces.iter_mut().zip(limbs).for_each(|(p, limb)| p.limb = limb);
        body.leg = body.leg.max(leg);
        if body.pieces.iter().all(|p| p.limb.kind == 0) {
            body.pieces.clear();
        }
        body
    }

    /// Pasa el tiempo para el cuerpo.
    pub fn step(&mut self, seconds: f32, walker: &Walker, wet: f32, fps: f32) {
        let speed = walker.velocity[0].hypot(walker.velocity[2]);
        let grounded = walker.air < 0.12;
        self.gait.step(&Step { seconds, speed, leg: self.leg, height: walker.height, grounded, wet });
        if let Some(last) = self.clip {
            let usual = WALK * (walker.height / TALL).sqrt();
            // Parado, la próxima vez empieza por el principio.
            self.at = if self.gait.stride < 0.02 { 0.0 } else { (self.at + seconds * fps * (speed / usual).clamp(0.5, 2.5)) % last as f32 };
        }
    }

    /// Le da la postura que toca. `ground` lleva de los ejes en que nació, con los pies en
    /// el origen, a donde está; `start` es como estaba entonces.
    pub fn pose(&self, scene: &mut Scene, hero: &Hero, ground: Affine, height: f32) {
        let start = Affine::rotation(hero.start.rotation);
        let Some(o) = scene.get_mut(hero.id) else { return };
        if self.clip.is_some() {
            let turns: Vec<Vec3> = o.bones().iter().map(|b| b.track.at(self.at).map_or(b.turn, Vec3::from_array) * self.gait.stride).collect();
            o.turn_bones(&turns, 0);
            return;
        }
        if self.bones.iter().any(|l| l.kind != 0) {
            // Los ejes del cuerpo, vistos desde los huesos.
            let Some(back) = start.inverse() else { return };
            let turn = |(b, l): (&edilpir_scene::Bone, &Limb)| {
                let [x, z] = self.gait.limb(l);
                (back * Affine::rotation(vec3(x, 0.0, z)) * start * Affine::rotation(b.turn)).euler()
            };
            let turns: Vec<Vec3> = o.bones().iter().zip(&self.bones).map(turn).collect();
            o.turn_bones(&turns, 0);
        }
        // Todo el cuerpo sube, baja y se inclina.
        let [up, lean, sway] = self.gait.body(height, self.leg > 0.0);
        let bend = Affine { t: Vec3::Y * up, ..Affine::rotation(vec3(lean, 0.0, sway)) };
        let whole = ground * bend;
        let Some(back) = ground.inverse() else { return };
        carry(o, &(whole * back));
        scene.follow();
        let Some(back) = whole.inverse() else { return };
        let mut moves: Vec<Option<Affine>> = Vec::with_capacity(self.pieces.len());
        for piece in &self.pieces {
            let above = piece.parent.and_then(|p| moves[p]);
            let own = (piece.limb.kind != 0).then(|| turned(&piece.limb, self.gait.limb(&piece.limb)));
            let all = match (above, own) {
                (Some(a), Some(b)) => Some(a * b),
                (a, b) => a.or(b),
            };
            if let Some(all) = all
                && let Some(o) = scene.get_mut(piece.id)
            {
                carry(o, &(whole * all * back));
            }
            moves.push(all);
        }
    }
}

impl Game {
    /// Coloca el cuerpo como toca en este instante, solo para que se vea: los scripts y lo
    /// que choca no se enteran.
    pub(super) fn show_body(&mut self, seconds: f32) {
        let Some(hero) = &self.hero else { return };
        self.body.step(seconds, &self.walker, self.wet, self.base.timeline.fps.max(1) as f32);
        let place = Affine { t: Vec3::from_array(self.walker.feet), ..Affine::rotation(vec3(0.0, self.facing, 0.0)) };
        self.body.pose(&mut self.now, hero, place, self.walker.height);
        // Lo que lleva encima y mueven los scripts, donde lo han dejado.
        let own = self.own();
        for (id, place) in self.coded.iter().flat_map(|c| c.kept()).filter(|p| own.contains(p.0)) {
            if let Some(o) = self.now.get_mut(*id) {
                o.transform = *place;
            }
        }
    }

    /// Qué parte del cuerpo está en el agua, y hacia dónde va.
    pub(super) fn soak(&mut self) -> Vec3 {
        let (feet, height) = (Vec3::from_array(self.walker.feet), self.walker.height);
        let (mut wet, mut flow) = self.simulation.as_ref().map_or((0.0, Vec3::ZERO), |s| s.wet(feet, self.walker.radius, height));
        for (id, _, _) in self.roles.iter().filter(|r| r.1.kind == RoleKind::Water) {
            let Some((low, high)) = Scene::bounds(self.now.objects.iter().filter(|o| o.id == *id)) else { continue };
            let over = |v: f32, low: f32, high: f32| v >= low && v <= high;
            // Un plano es la superficie de un mar.
            let bottom = if high.y - low.y < height * 0.1 { f32::MIN } else { low.y };
            if over(feet.x, low.x, high.x) && over(feet.z, low.z, high.z) && feet.y + height > bottom {
                let share = ((high.y - feet.y) / height).clamp(0.0, 1.0);
                if share > wet {
                    (wet, flow) = (share, Vec3::ZERO);
                }
            }
        }
        if wet > 0.08 && self.wet <= 0.08 && self.walker.velocity[1] < -2.0 {
            self.splash();
        }
        // De un fotograma a otro las gotas bailan un poco.
        self.wet += (wet - self.wet) * 0.35;
        flow
    }

    /// Un chapoteo: ruido que se va haciendo grave.
    fn splash(&mut self) {
        if !cfg!(test) {
            const RATE: f32 = 44_100.0;
            let (mut seed, mut low) = (0x2545_F491u32, 0.0f32);
            let wave = |i: usize| {
                let t = i as f32 / RATE;
                seed ^= seed << 13;
                seed ^= seed >> 17;
                seed ^= seed << 5;
                let noise = seed as f32 / u32::MAX as f32 * 2.0 - 1.0;
                low += (noise - low) * (0.35 * (-t * 7.0).exp() + 0.02);
                [(low * (t * 200.0).min(1.0) * (-t * 6.0).exp() * 16_000.0) as i16; 2]
            };
            self.sound = Player::start((0..(RATE * 0.6) as usize).map(wave).collect(), 44_100);
        }
    }

    /// Hasta dónde baja lo que empuja a los cuerpos: si pisa una tela, la hunde un poco.
    pub(super) fn press(&self) -> f32 {
        let w = &self.walker;
        let usual = w.feet[1] + w.height * 0.2;
        if !w.grounded || self.cloths.is_empty() {
            return usual;
        }
        let feet = Vec3::from_array(w.feet);
        let cloths = only(&self.now, &self.cloths);
        let (from, to) = (feet + Vec3::Y * (w.height * 0.2), feet - Vec3::Y * (w.height * 0.06));
        if clear(from.to_array(), to.to_array(), &cloths) == 1.0 {
            return usual;
        }
        let Some(around) = level(w.feet, w.radius, &cloths) else { return usual };
        (around - w.height * SAG).max(w.feet[1] - w.height * 0.03).min(usual)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::{cube, cylinder, plane};
    use edilpir_scene::Bone;

    fn game(scene: Scene, hero: ObjectId) -> Game {
        let mut own = scene.clone();
        own.pose(0.0);
        let mut game = Game::new((scene, own), vec![hero], Orbit::framing(None), &Arc::new(Pool::new(4)));
        game.yaw = 0.0;
        game
    }

    fn run(g: &mut Game, seconds: f32) {
        (0..(seconds * 60.0) as u32).for_each(|_| g.advance(1.0 / 60.0));
    }

    fn block(scene: &mut Scene, name: &str, at: Vec3, size: Vec3) -> ObjectId {
        let o = scene.add(name, Arc::new(cube(1.0)), false);
        (o.transform.position, o.transform.scale) = (at, size);
        o.id
    }

    /// Un muñeco de cajas: cuerpo, dos piernas con sus botas y dos brazos.
    fn doll(scene: &mut Scene, at: Vec3) -> [ObjectId; 5] {
        let body = block(scene, "Cuerpo", at + vec3(0.0, 1.1, 0.0), vec3(0.5, 0.8, 0.3));
        let mut one = |x: f32, y: f32, size: Vec3, parent| {
            let id = block(scene, "Caja", at + vec3(x, y, 0.0), size);
            scene.set_parent(id, Some(parent));
            id
        };
        let legs = [-0.14, 0.14].map(|x| one(x, 0.4, vec3(0.16, 0.7, 0.16), body));
        let boot = one(-0.14, 0.06, vec3(0.18, 0.12, 0.3), legs[0]);
        let arm = [-0.34, 0.34].map(|x| one(x, 1.15, vec3(0.12, 0.6, 0.12), body))[0];
        [body, legs[0], legs[1], boot, arm]
    }

    #[test]
    fn a_doll_of_boxes_moves_its_legs_only_when_it_walks() {
        let mut scene = crate::new_scene();
        scene.add("Suelo", Arc::new(plane(40.0)), false);
        let [body, left, right, boot, arm] = doll(&mut scene, Vec3::ZERO);
        let mut g = game(scene, body);
        let z = |g: &Game, id| g.now.get(id).unwrap().transform.position.z - g.walker.feet[2];
        run(&mut g, 0.5);
        for id in [body, left, right, boot, arm] {
            assert!(z(&g, id).abs() < 0.03, "{}", z(&g, id));
        }
        g.held.push(Key::Char('W'));
        run(&mut g, 0.5);
        let mut most = [0.0f32; 3];
        for _ in 0..60 {
            g.advance(1.0 / 60.0);
            let [a, b, c] = [left, right, boot].map(|id| z(&g, id));
            most = [most[0].max(a), most[1].max(b), most[2].max(c.abs())];
            // Cuando una va delante la otra va detrás, y la bota va con su pierna.
            assert!(a.abs() < 0.1 || (a - b).abs() > a.abs(), "{a} {b}");
            assert!(a.abs() < 0.08 || a * c > 0.0, "{a} {c}");
        }
        assert!(most[0] > 0.08 && most[1] > 0.08 && most[2] > most[0] * 1.5, "{most:?}");
        g.held.clear();
        run(&mut g, 1.5);
        assert!(z(&g, left).abs() < 0.03 && z(&g, boot).abs() < 0.05);
        // La escena de la que se partió no se entera.
        assert!(g.base.get(left).unwrap().transform.rotation == Vec3::ZERO);
    }

    #[test]
    fn bones_walk_alone_or_with_their_own_keys() {
        let mut scene = crate::new_scene();
        scene.add("Suelo", Arc::new(plane(40.0)), false);
        let o = scene.add("Muñeco", Arc::new(cylinder(0.25, 1.8, 16).subdivided().subdivided()), true);
        let id = o.id;
        let low = o.mesh.bounds().unwrap().0.y;
        o.transform.position.y = -low;
        let bone = |name, parent, a: [f32; 2], b: [f32; 2]| Bone::new(name, parent, vec3(a[0], a[1] + low, 0.0), vec3(b[0], b[1] + low, 0.0));
        let legs = |x: f32, first| [bone("muslo", Some(0), [x, 0.8], [x, 0.4]), bone("pie", Some(first), [x, 0.4], [x, 0.02])];
        let [a, b] = legs(0.12, 1);
        let [c, d] = legs(-0.12, 3);
        o.set_bones(vec![bone("tronco", None, [0.0, 0.8], [0.0, 1.7]), a, b, c, d]).unwrap();
        let mut keyed = scene.clone();
        let mut g = game(scene, id);
        let turns = |g: &Game| -> Vec<f32> { g.now.get(id).unwrap().bones().iter().map(|b| b.turn.x).collect() };
        g.held.push(Key::Char('W'));
        run(&mut g, 0.4);
        let mut most = 0.0f32;
        for _ in 0..40 {
            g.advance(1.0 / 60.0);
            let t = turns(&g);
            assert!(t[0] == 0.0 && t[1] * t[3] <= 0.001 && t[2] >= 0.0 && t[4] >= 0.0, "{t:?}");
            most = most.max(t[1].abs());
        }
        assert!(most > 0.3, "{most}");
        // Con claves, andar es lo que digan.
        let o = keyed.get_mut(id).unwrap();
        for (frame, x) in [(0, 0.0), (10, 1.0), (20, 0.0)] {
            o.bone_track(1).unwrap().set(frame, [x, 0.0, 0.0]);
        }
        let mut g = game(keyed, id);
        run(&mut g, 0.5);
        assert!(turns(&g)[1].abs() < 0.02, "{:?}", turns(&g));
        g.held.push(Key::Char('W'));
        let mut most = 0.0f32;
        for _ in 0..90 {
            g.advance(1.0 / 60.0);
            most = most.max(turns(&g)[1]);
            assert!(turns(&g)[3] == 0.0);
        }
        assert!(most > 0.8, "{most}");
    }

    #[test]
    fn stands_on_a_canvas_that_sags_and_goes_through_a_curtain() {
        let mut scene = crate::new_scene();
        scene.add("Suelo", Arc::new(plane(40.0)), false).physics = Physics::new(PhysicsKind::Wall);
        let cloth = |scene: &mut Scene, at: Vec3, turn: f32, held: fn(&Vec3) -> bool| {
            let n = 25u32;
            let points = (0..n * n).map(|i| vec3((i % n) as f32, 0.0, (i / n) as f32) * (4.0 / (n - 1) as f32) - vec3(2.0, 0.0, 2.0)).collect();
            let squares = (0..n * (n - 1)).filter(|i| i % n + 1 < n);
            let faces = squares.flat_map(|i| [[i, i + n, i + n + 1], [i, i + n + 1, i + 1]]).collect();
            let o = scene.add("Lona", Arc::new(Mesh::new(points, faces).unwrap()), false);
            (o.transform.position, o.transform.rotation.x) = (at, turn);
            o.physics = Physics::new(PhysicsKind::Cloth);
            let pins: Vec<Vec3> = o.base().positions().iter().copied().filter(held).collect();
            o.set_pins(&pins);
            o.id
        };
        let canvas = cloth(&mut scene, vec3(0.0, 1.5, 0.0), 0.0, |p| p.x.abs().max(p.z.abs()) > 1.99);
        cloth(&mut scene, vec3(0.0, 2.1, -8.0), std::f32::consts::FRAC_PI_2, |p| p.z < -1.99);
        let hero = block(&mut scene, "Personaje", vec3(0.0, 2.6, 0.0), vec3(0.6, 1.6, 0.6));
        let mut g = game(scene, hero);
        run(&mut g, 2.0);
        let feet = g.walker.feet[1];
        assert!(g.walker.grounded && (0.9..1.49).contains(&feet), "{:?}", g.walker);
        run(&mut g, 1.5);
        assert!(g.walker.grounded && (g.walker.feet[1] - feet).abs() < 0.12, "{feet} {:?}", g.walker);
        let low = Scene::bounds(g.now.objects.iter().filter(|o| o.id == canvas)).unwrap().0.y;
        assert!(low < 1.47, "no se hunde: {low}");
        // La cortina se aparta.
        (g.walker.feet, g.walker.velocity) = ([0.0, 0.0, -6.5], [0.0; 3]);
        g.held.push(Key::Char('W'));
        run(&mut g, 1.2);
        assert!(g.walker.feet[2] < -8.8, "{:?}", g.walker.feet);
    }

    #[test]
    fn swims_in_a_tank_and_in_a_sea() {
        let mut scene = crate::new_scene();
        scene.add("Suelo", Arc::new(plane(40.0)), false).physics = Physics::new(PhysicsKind::Wall);
        for (x, z, w, d) in [(1.6, 0.0, 0.2, 3.4), (-1.6, 0.0, 0.2, 3.4), (0.0, 1.6, 3.0, 0.2), (0.0, -1.6, 3.0, 0.2)] {
            let id = block(&mut scene, "Pared", vec3(x, 1.5, z), vec3(w, 3.0, d));
            scene.get_mut(id).unwrap().physics = Physics::new(PhysicsKind::Wall);
        }
        let water = block(&mut scene, "Agua", vec3(0.0, 1.2, 0.0), vec3(2.96, 2.3, 2.96));
        scene.get_mut(water).unwrap().physics = Physics::new(PhysicsKind::Liquid);
        let hero = block(&mut scene, "Personaje", vec3(0.0, 3.6, 0.0), vec3(0.6, 1.2, 0.6));
        let mut dry = scene.clone();
        let mut g = game(scene, hero);
        run(&mut g, 4.0);
        assert!(g.wet > 0.4 && g.walker.feet[1] > 0.4, "{} {:?}", g.wet, g.walker);
        // Sin física: un plano a dos metros es la superficie de un mar.
        dry.objects.retain(|o| o.id == hero || &*o.name == "Suelo");
        let sea = dry.add("Mar", Arc::new(plane(30.0)), false);
        (sea.transform.position.y, sea.role) = (2.0, Role::new(RoleKind::Water));
        let mut g = game(dry, hero);
        run(&mut g, 8.0);
        assert!((g.walker.feet[1] - (2.0 - 1.2 * 0.8)).abs() < 0.08 && !g.walker.grounded, "{:?}", g.walker);
        g.walker.feet[1] = 0.0;
        g.held.push(Key::Space);
        run(&mut g, 1.2);
        assert!(g.walker.feet[1] > 0.7, "{:?}", g.walker);
    }
}
