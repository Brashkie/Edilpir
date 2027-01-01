//! Jugar: se anda por la escena con el teclado y el ratón, con la física en marcha. El
//! documento no cambia: todo pasa en una copia que se tira al salir.
//!
//! Con algo elegido, eso es el personaje y se le ve desde atrás; sin nada, se mira por sus
//! ojos.

mod body;
mod coded;

use super::*;
use crate::script::{self, Fault, Source};
use body::Body;
use coded::Coded;
use crate::package::{self, Package};
use edilpir_geometry::cylinder;
use edilpir_kernels::render::fit;
use edilpir_kernels::walk::{Obstacle, Walker, Wish, clear};
use edilpir_platform::Player;
use edilpir_scene::{Physics, PhysicsKind, Role, RoleKind, Simulation};
use std::collections::HashMap;
use std::ffi::c_void;

/// Lo que mide quien no tiene cuerpo.
const TALL: f32 = 1.7;
/// Metros por segundo de alguien de esa altura.
const WALK: f32 = 3.2;
const RUN: f32 = 6.5;
/// Hasta dónde salta, en partes de su altura.
const LEAP: f32 = 0.62;
/// Radianes por píxel del ratón.
const TURN: f32 = 0.0026;
/// Lo que se espera a que pise el suelo desde que se pide saltar.
const EAGER: f32 = 0.15;
/// Fotogramas de física que se intentan recuperar de una vez. Con más, un ordenador que no
/// da abasto cada vez iría peor: es mejor que el tiempo pase despacio.
const MOST_STEPS: u32 = 3;
/// Milisegundos que puede costar una imagen antes de dibujarla más pequeña, y con cuántos ya
/// sobra tiempo para hacerla más grande.
const COST: (f32, f32) = (18.0, 12.0);
/// Lo más pequeña que se dibuja, por lado.
const LEAST: f32 = 0.5;
/// Entre dos imágenes: más de 75 por segundo no se notan.
const PACE: Duration = Duration::from_micros(13_300);

unsafe extern "C" {
    fn edilpir_play_overlay(ui: *mut c_void, r: *const Rect, board: *const Board, figures: *const panels::Text);
}

/// Cómo va la partida. Coincide con `Board` en `crates/kernels/native/gizmo.zig`.
#[derive(Clone, Copy, Default)]
#[repr(C)]
struct Board {
    /// Lo que se ve aún de la explicación de las teclas, y del último daño.
    seen: f32,
    hurt: f32,
    paused: bool,
    won: bool,
    found: u32,
    total: u32,
    points: f32,
    seconds: f32,
    falls: u32,
    /// Es un juego exportado: no hay editor al que volver.
    alone: bool,
    /// Lo que dice un script, y los segundos que le quedan.
    said: panels::Text,
    left: f32,
}

/// Lo que suena al pasar algo: notas seguidas, en hercios.
const COIN: &[f32] = &[988.0, 1319.0];
const LEAPING: &[f32] = &[330.0, 494.0, 659.0];
const HURT: &[f32] = &[220.0, 156.0];
const WON: &[f32] = &[523.0, 659.0, 784.0, 1047.0];

/// Notas con timbre de campana pequeña.
fn chime(notes: &[f32]) -> Vec<[i16; 2]> {
    const RATE: f32 = 44_100.0;
    let (each, last) = (0.08, 0.35);
    let count = ((notes.len() as f32 * each + last) * RATE) as usize;
    (0..count)
        .map(|i| {
            let t = i as f32 / RATE;
            let sum: f32 = notes
                .iter()
                .enumerate()
                .map(|(n, hz)| (hz, t - n as f32 * each))
                .filter(|(_, t)| *t >= 0.0)
                .map(|(hz, t)| {
                    let wave = (t * hz * TAU).sin() + 0.35 * (t * hz * 2.0 * TAU).sin();
                    wave * (-t * 11.0).exp() * (t * 400.0).min(1.0)
                })
                .sum();
            [(sum * 5000.0).clamp(-32000.0, 32000.0) as i16; 2]
        })
        .collect()
}

/// Dónde está en un instante algo que se mueve solo.
fn moved(role: &Role, start: Transform, time: f32) -> Transform {
    let axis = AXES[role.axis.min(2) as usize];
    let turned = |axis: Vec3, angle: f32| (Affine::rotation(axis * (angle % TAU)) * Affine::rotation(start.rotation)).euler();
    match role.kind {
        RoleKind::Spin => Transform { rotation: turned(axis, role.speed.to_radians() * time), ..start },
        RoleKind::Shuttle => {
            let part = 0.5 - 0.5 * (time / role.speed.max(0.05) * TAU).cos();
            Transform { position: start.position + axis * (role.amount * part), ..start }
        }
        // Da vueltas y flota, para que se vea que se puede coger.
        RoleKind::Treasure => {
            let up = Vec3::Y * (0.06 * (time * 3.0 + start.position.x + start.position.z).sin());
            Transform { position: start.position + up, rotation: turned(Vec3::Y, time * 2.0), ..start }
        }
        _ => start,
    }
}

/// El personaje: de dónde salió y cómo se coloca respecto a donde pisa.
struct Hero {
    id: ObjectId,
    start: Transform,
    offset: Vec3,
}

pub(super) struct Game {
    /// La escena al empezar, la del último paso de la física, y como está ahora.
    base: Scene,
    posed: Scene,
    now: Scene,
    simulation: Option<Simulation>,
    /// Lo que empuja a los cuerpos por donde pasa quien camina.
    pusher: ObjectId,
    hero: Option<Hero>,
    body: Body,
    walker: Walker,
    /// Qué parte de él está en un líquido.
    wet: f32,
    /// Las telas, que ceden bajo los pies.
    cloths: HashSet<ObjectId>,
    /// Adónde mira el personaje, y la cámara.
    facing: f32,
    yaw: f32,
    pitch: f32,
    distance: f32,
    /// La que tiene de verdad: menos, si algo se pone por medio.
    near: f32,
    /// Altura de los ojos, que sube los escalones poco a poco.
    eyes: f32,
    held: Vec<Key>,
    /// Segundos que quedan para poder saltar.
    jump: f32,
    frame: u32,
    /// Tiempo que la física lleva de retraso.
    late: f32,
    /// Segundos de juego.
    time: f32,
    last: Instant,
    paused: bool,
    /// Donde empezó, para volver.
    born: Walker,
    /// Los que hacen algo, y cuántos de ellos son hijos de otro: van al final.
    roles: Vec<(ObjectId, Role, bool)>,
    /// Con los que no se choca, y los ya recogidos.
    airy: HashSet<ObjectId>,
    gone: HashSet<ObjectId>,
    board: Board,
    sound: Option<Player>,
    /// Un suelo por debajo de todo, para no caer sin fin.
    ground: Mesh,
    /// Si ese es el único suelo que hay, se ve la cuadrícula.
    bare: bool,
    chosen: Vec<ObjectId>,
    orbit: Orbit,
    /// Tamaño al que se dibuja, por lado, y lo que cuesta.
    detail: f32,
    cost: f32,
    /// Cómo eran el color y el brillo de los que los han cambiado.
    first: HashMap<ObjectId, ([f32; 3], f32)>,
    /// Los scripts en marcha, lo último que han escrito y por qué se han parado.
    coded: Option<Box<Coded>>,
    pub notes: Vec<String>,
    pub fault: Option<Fault>,
}

/// Con lo que se choca de una escena: lo que se ve, menos quien camina y lo que lleva.
fn obstacles<'a>(scene: &'a Scene, ground: &'a Mesh, own: &HashSet<ObjectId>) -> Vec<Obstacle<'a>> {
    let solid = |o: &&Shared| {
        let owner = o.id.owner();
        let kind = scene.get(owner).map_or(PhysicsKind::None, |w| w.physics.kind);
        let loose = kind == PhysicsKind::Liquid;
        let dust = o.id == owner.hair() || scene.get(owner).is_some_and(|w| w.swarm().is_some()) && o.id != owner;
        !o.hidden && !loose && !dust && !own.contains(&owner)
    };
    let cloth = |o: &Shared| scene.get(o.id.owner()).is_some_and(|w| w.physics.kind == PhysicsKind::Cloth);
    let place = |o: &'a Shared| {
        let mut own = shape(&o.mesh, o.transform.matrix())?;
        own.soft = cloth(o);
        Some(own)
    };
    let mut all: Vec<Obstacle> = scene.objects.iter().filter(solid).filter_map(place).collect();
    all.extend(shape(ground, Affine::IDENTITY));
    all
}

/// Las mallas de unos objetos, choquen o no.
fn only<'a>(scene: &'a Scene, ids: &HashSet<ObjectId>) -> Vec<Obstacle<'a>> {
    scene.objects.iter().filter(|o| !o.hidden && ids.contains(&o.id.owner())).filter_map(|o| shape(&o.mesh, o.transform.matrix())).collect()
}

fn shape(mesh: &Mesh, place: Affine) -> Option<Obstacle<'_>> {
    let (low, high) = mesh.bounds()?;
    // SAFETY: las mallas solo se hacen con triángulos que usan sus puntos.
    Some(unsafe { Obstacle::new(Vec3::arrays(mesh.positions()), mesh.triangles(), (low.to_array(), high.to_array()), mesh.groups(), place.columns()) })
}

impl Game {
    /// `base` es la escena sin lo que se calcula de unos objetos a partir de otros.
    fn new((base, scene): (Scene, Scene), chosen: Vec<ObjectId>, orbit: Orbit, pool: &Arc<Pool>) -> Game {
        let camera = orbit.camera();
        let hero = chosen.first().filter(|_| chosen.len() == 1).and_then(|&id| {
            let whole = scene.descendants(&HashSet::from([id]));
            let own = scene.objects.iter().filter(|o| (o.id == id || whole.contains(&o.id)) && !o.hidden);
            let (low, high) = Scene::bounds(own)?;
            let size = high - low;
            // Un suelo no anda.
            (size.y > 0.05 && size.y * 6.0 > size.x.max(size.z)).then_some((id, low, high))
        });
        let bounds = Scene::bounds(scene.objects.iter().filter(|o| !o.hidden));
        let lowest = bounds.map_or(0.0, |(low, _)| low.y.min(0.0));
        let far = 1e4;
        let corner = |x: f32, z: f32| vec3(x * far, lowest, z * far);
        let ground = Mesh::new(vec![corner(-1.0, -1.0), corner(1.0, -1.0), corner(1.0, 1.0), corner(-1.0, 1.0)], vec![[0, 2, 1], [0, 3, 2]]);
        let ground = ground.unwrap_or_default();
        let [_, _, _, distance, yaw, pitch] = orbit.values();
        let (feet, radius, height) = match hero {
            Some((_, low, high)) => {
                let (middle, size) = ((low + high) * 0.5, high - low);
                (vec3(middle.x, low.y, middle.z), (size.x.min(size.z) * 0.5).clamp(size.y * 0.12, size.y * 0.5), size.y)
            }
            None => {
                // Desde fuera se mira todo, pero se empieza dentro.
                let (low, high) = bounds.unwrap_or((camera.eye, camera.eye));
                let (middle, half) = ((low + high) * 0.5, (high - low) * 0.45);
                let Vec3 { x, y, z } = camera.eye;
                let inside = |v: f32, middle: f32, half: f32| v.clamp(middle - half, middle + half);
                let feet = vec3(inside(x, middle.x, half.x), y - TALL * 0.92, inside(z, middle.z, half.z));
                (feet, TALL * 0.17, TALL)
            }
        };
        let hero = hero.and_then(|(id, ..)| {
            let start = scene.get(id)?.transform;
            Some(Hero { id, start, offset: start.position - feet })
        });
        let walker = Walker { feet: feet.to_array(), velocity: [0.0; 3], radius, height, grounded: false, air: 1.0 };
        let mut game = Game {
            now: scene,
            posed: base.clone(),
            base,
            simulation: None,
            pusher: ObjectId(0),
            hero,
            body: Body::default(),
            wet: 0.0,
            cloths: HashSet::new(),
            born: walker,
            walker,
            roles: Vec::new(),
            airy: HashSet::new(),
            gone: HashSet::new(),
            board: Board::default(),
            sound: None,
            facing: 0.0,
            yaw,
            pitch: pitch.clamp(-1.0, 1.2),
            distance: distance.clamp(height * 1.5, height * 5.0),
            near: 0.0,
            eyes: feet.y,
            held: Vec::new(),
            jump: 0.0,
            frame: 0,
            late: 0.0,
            time: 0.0,
            last: Instant::now(),
            paused: false,
            ground,
            bare: false,
            chosen,
            orbit,
            detail: 0.8,
            cost: 0.0,
            first: HashMap::new(),
            coded: None,
            notes: Vec::new(),
            fault: None,
        };
        // El mismo número en todas: las copias que hagan los scripts van detrás.
        for scene in [&mut game.base, &mut game.posed, &mut game.now] {
            game.pusher = scene.reserve();
        }
        game.near = game.distance;
        if let Some(hero) = &game.hero {
            game.body = Body::new(&game.now, &mut game.base, hero.id, feet, height);
        }
        let cloth = |o: &&Shared| o.physics.kind == PhysicsKind::Cloth;
        game.cloths = game.base.objects.iter().filter(cloth).map(|o| o.id).collect();
        game.assign();
        if game.hero.is_none() {
            // La cámara suele estar en alto: se empieza ya abajo.
            let below = vec3(feet.x, lowest - 1.0, feet.z);
            let top = Vec3::from_array(game.walker.feet) + Vec3::Y * height;
            let all = obstacles(&game.now, &game.ground, &HashSet::new());
            let part = clear(top.to_array(), below.to_array(), &all);
            game.walker.feet = (top + (below - top) * part).to_array();
            game.eyes = game.walker.feet[1];
        }
        game.bare = {
            let (start, down) = (Vec3::from_array(game.walker.feet) + Vec3::Y * (height * 0.5), Vec3::Y * (height + 2.0));
            let mut all = obstacles(&game.now, &game.ground, &game.own());
            all.pop();
            clear(start.to_array(), (start - down).to_array(), &all) == 1.0
        };
        game.born = game.walker;
        game.simulate(pool);
        game
    }

    /// Apunta lo que hace cada objeto.
    fn assign(&mut self) {
        let hero = self.hero.as_ref().map(|h| h.id);
        let acts = |o: &&Shared| o.role.kind != RoleKind::None && Some(o.id) != hero && !o.hidden;
        self.roles = self.base.objects.iter().filter(acts).map(|o| (o.id, o.role, o.parent().is_some())).collect();
        self.roles.sort_by_key(|r| r.2);
        let airy: HashSet<ObjectId> = self.roles.iter().filter(|r| r.1.is_airy()).map(|r| r.0).collect();
        self.airy = self.base.descendants(&airy);
        self.airy.extend(airy);
        self.board.total = self.roles.iter().filter(|r| r.1.kind == RoleKind::Treasure).count() as u32;
    }

    /// Un objeto y lo que cuelga de él.
    fn with_parts(&self, id: ObjectId) -> HashSet<ObjectId> {
        let mut all = self.base.descendants(&HashSet::from([id]));
        all.insert(id);
        all
    }

    /// Lo que se mueve solo y puede llevar a alguien encima.
    fn carriers(&self) -> impl Iterator<Item = (ObjectId, Role)> {
        self.roles.iter().filter(|r| matches!(r.1.kind, RoleKind::Spin | RoleKind::Shuttle)).map(|r| (r.0, r.1))
    }

    /// Sobre cuál de los que se mueven está.
    fn ridden(&self) -> Option<ObjectId> {
        if !self.walker.grounded {
            return None;
        }
        let feet = Vec3::from_array(self.walker.feet);
        let (from, to) = (feet + Vec3::Y * (self.walker.height * 0.2), feet - Vec3::Y * (self.walker.height * 0.1));
        let led = self.coded.iter().flat_map(|c| c.led());
        self.carriers().map(|c| c.0).chain(led).find(|&id| {
            let parts = self.with_parts(id);
            clear(from.to_array(), to.to_array(), &only(&self.now, &parts)) < 1.0
        })
    }

    /// Coloca lo que se mueve solo, primero los padres.
    fn set_roles(&mut self) {
        let mut roots = true;
        for (id, role, child) in &self.roles {
            if *child && std::mem::take(&mut roots) {
                self.now.follow();
            }
            if let Some(o) = self.now.get(*id) {
                let new = moved(role, o.transform, self.time);
                if new != o.transform
                    && let Some(o) = self.now.get_mut(*id)
                {
                    o.transform = new;
                }
            }
            if *child {
                self.now.follow();
            }
        }
        if roots && !self.roles.is_empty() {
            self.now.follow();
        }
        for id in &self.gone {
            if let Some(o) = self.now.get_mut(*id) {
                o.hidden = true;
            }
        }
    }

    fn play(&mut self, notes: &[f32]) {
        // Las pruebas no hacen ruido.
        if !cfg!(test) {
            self.sound = Player::start(chime(notes), 44_100);
        }
    }

    /// Lo que pasa al tocar cada cosa.
    fn touch(&mut self) {
        let reach = self.walker.height * 0.03;
        for (id, role, _) in self.roles.clone() {
            let acts = matches!(role.kind, RoleKind::Treasure | RoleKind::Spring | RoleKind::Danger | RoleKind::Goal);
            if !acts || self.gone.contains(&id) || (role.kind == RoleKind::Spring && !self.walker.grounded) {
                continue;
            }
            let parts = self.with_parts(id);
            if !self.walker.touches(&only(&self.now, &parts), reach) {
                continue;
            }
            match role.kind {
                RoleKind::Treasure => {
                    self.gone.extend(parts);
                    self.board.found += 1;
                    self.board.points += role.amount;
                    self.play(COIN);
                }
                RoleKind::Spring => {
                    // Solo desde arriba: rozarlo de lado no cuenta.
                    let feet = Vec3::from_array(self.walker.feet);
                    let (from, to) = (feet + Vec3::Y * (self.walker.height * 0.2), feet - Vec3::Y * (reach * 2.0));
                    if clear(from.to_array(), to.to_array(), &only(&self.now, &parts)) < 1.0 {
                        self.walker.velocity[1] = (2.0 * self.base.world.gravity.max(0.0) * role.amount.max(0.0)).sqrt();
                        (self.walker.grounded, self.walker.air) = (false, 1.0);
                        self.play(LEAPING);
                    }
                }
                RoleKind::Danger => return self.fall(),
                _ => self.win(),
            }
        }
        let goal = self.roles.iter().any(|r| r.1.kind == RoleKind::Goal);
        if !goal && self.board.total > 0 && self.board.found == self.board.total {
            self.win();
        }
    }

    /// Vuelve al principio.
    fn fall(&mut self) {
        self.walker = self.born;
        self.eyes = self.born.feet[1];
        self.board.falls += 1;
        self.board.hurt = 1.0;
        self.play(HURT);
    }

    /// Una nota que dura lo que se pida.
    fn beep(&mut self, hertz: f32, seconds: f32) {
        if !cfg!(test) {
            const RATE: f32 = 44_100.0;
            let count = (seconds * RATE) as usize;
            let wave = |i: usize| {
                let t = i as f32 / RATE;
                // Entra y sale en unos milisegundos, para que no chasquee.
                let edge = (t * 300.0).min((seconds - t) * 300.0).clamp(0.0, 1.0);
                let phase = t * hertz * TAU;
                [((phase.sin() + 0.25 * (phase * 3.0).sin()) * edge * 5000.0) as i16; 2]
            };
            self.sound = Player::start((0..count).map(wave).collect(), 44_100);
        }
    }

    fn win(&mut self) {
        if !self.board.won {
            self.board.won = true;
            self.play(WON);
        }
    }

    /// Prepara la física. El personaje no participa: en su lugar, un cilindro que empuja.
    fn simulate(&mut self, pool: &Arc<Pool>) {
        let mut scene = self.base.clone();
        if let Some(hero) = &self.hero
            && let Some(o) = scene.get_mut(hero.id)
        {
            o.physics.kind = PhysicsKind::None;
        }
        if !scene.is_physical() {
            return;
        }
        let w = &self.walker;
        // Algo más ancho que él, para llegar antes de que choque, y sin tocar lo que pisa.
        let body = scene.add("", Arc::new(cylinder(w.radius * 1.08, w.height * 0.8, 16)), false);
        (body.physics, body.hidden, body.id) = (Physics::new(PhysicsKind::Wall), true, self.pusher);
        body.transform = self.push();
        self.simulation = Simulation::new(&scene, pool.clone()).ok();
    }

    fn push(&self) -> Transform {
        let [x, _, z] = self.walker.feet;
        let position = vec3(x, self.press() + self.walker.height * 0.4, z);
        Transform { position, ..Default::default() }
    }

    /// El personaje y lo que cuelga de él.
    fn own(&self) -> HashSet<ObjectId> {
        self.hero.as_ref().map_or_else(HashSet::new, |h| self.with_parts(h.id))
    }

    fn has(&self, keys: [Key; 2]) -> f32 {
        keys.iter().any(|k| self.held.contains(k)) as u8 as f32
    }

    /// Pasa el tiempo. La escena queda sin lo que se calcula de unos objetos a partir de otros.
    fn advance(&mut self, seconds: f32) {
        self.time += seconds;
        if !self.board.won {
            self.board.seconds += seconds;
        }
        self.board.hurt = (self.board.hurt - seconds * 1.8).max(0.0);
        self.advance_physics(seconds);

        // Lo que lleva a quien camina se mueve antes que él.
        let ridden = self.ridden().and_then(|id| Some((id, self.now.get(id)?.transform.matrix().inverse()?)));
        self.now = self.posed.clone();
        self.set_roles();
        self.set_placed();
        if let Some((id, back)) = ridden
            && let Some(o) = self.now.get(id)
        {
            let feet = Vec3::from_array(self.walker.feet);
            let carried = o.transform.matrix().point(back.point(feet));
            self.eyes += carried.y - feet.y;
            self.walker.feet = carried.to_array();
        }
        self.walk(seconds);
        self.touch();
        if let Some(hero) = &self.hero {
            let turned = Affine::rotation(vec3(0.0, self.facing, 0.0));
            let first = hero.start.rotation;
            // De pie basta un ángulo, y es el que leen los scripts.
            let upright = first.x == 0.0 && first.z == 0.0;
            let rotation = if upright { vec3(0.0, self.facing + first.y, 0.0) } else { (turned * Affine::rotation(first)).euler() };
            let position = Vec3::from_array(self.walker.feet) + turned.vector(hero.offset);
            if let Some(o) = self.now.get_mut(hero.id) {
                o.transform = Transform { position, rotation, ..hero.start };
            }
            self.now.follow();
        }
        if let Err(fault) = self.run_scripts(seconds) {
            self.fault = Some(fault);
        }
        self.show_body(seconds);
    }

    fn walk(&mut self, seconds: f32) {
        let ahead = self.has([Key::Char('W'), Key::Up]) - self.has([Key::Char('S'), Key::Down]);
        let aside = self.has([Key::Char('D'), Key::Right]) - self.has([Key::Char('A'), Key::Left]);
        let (s, c) = self.yaw.sin_cos();
        let way = vec3(-s, 0.0, -c) * ahead + vec3(c, 0.0, -s) * aside;
        // Los grandes dan pasos más largos, pero no tanto como miden.
        let size = (self.walker.height / TALL).sqrt();
        let speed = if self.held.contains(&Key::Shift) { RUN } else { WALK } * size;
        let gravity = self.base.world.gravity.max(0.0);
        let leap = (2.0 * gravity * LEAP * self.walker.height).sqrt();
        let flow = self.soak();
        let wish = Wish { way: (way.normalized() * speed).to_array(), jump: if self.jump > 0.0 { leap } else { 0.0 }, gravity, seconds, wet: self.wet, flow: flow.to_array(), rise: self.held.contains(&Key::Space) };
        let mut own = self.own();
        own.extend(&self.airy);
        self.walker.step(&wish, &obstacles(&self.now, &self.ground, &own));
        self.jump = if self.walker.velocity[1] > 0.0 && !self.walker.grounded { 0.0 } else { self.jump - seconds };
        self.eyes += (self.walker.feet[1] - self.eyes) * (1.0 - (-seconds * if self.walker.grounded { 14.0 } else { 40.0 }).exp());
        if way.length() > 0.0 {
            // Se da la vuelta por el lado corto.
            let turn = way.x.atan2(way.z) - self.facing;
            let turn = turn - (turn / TAU).round() * TAU;
            self.facing += turn * (1.0 - (-seconds * 12.0).exp());
        }
    }

    fn advance_physics(&mut self, seconds: f32) {
        if self.simulation.is_none() && !self.base.is_animated() {
            return;
        }
        let step = 1.0 / self.base.timeline.fps.max(1) as f32;
        self.late += seconds;
        let mut changed = false;
        for _ in 0..MOST_STEPS {
            if self.late < step {
                break;
            }
            self.late -= step;
            self.frame += 1;
            changed = true;
            let place = self.push();
            let placed = self.coded.iter().flat_map(|c| c.led());
            let led: Vec<_> = self.carriers().map(|c| c.0).chain(placed).filter_map(|id| Some((id, self.now.get(id)?.transform))).collect();
            if let Some(simulation) = &mut self.simulation {
                simulation.steer(self.pusher, &place);
                led.iter().for_each(|(id, to)| simulation.steer(*id, to));
                if simulation.advance().is_err() {
                    self.simulation = None;
                }
            }
        }
        self.late = self.late.min(step);
        if changed {
            self.posed = self.base.clone();
            // Con física el tiempo no vuelve atrás; sin ella, la animación se repite.
            let frame = if self.simulation.is_some() { self.frame } else { self.frame % (self.base.timeline.end + 1) };
            self.posed.pose(frame as f32);
            if let Some(simulation) = &mut self.simulation {
                simulation.show(&mut self.posed);
            }
        }
    }

    /// Desde dónde se mira.
    fn look(&mut self, seconds: f32) -> Orbit {
        let mut orbit = self.orbit;
        if orbit.is_flat() {
            orbit.toggle_flat();
        }
        let [x, _, z] = self.walker.feet;
        let height = self.walker.height;
        let head = vec3(x, self.eyes + height * 0.92, z);
        if self.hero.is_none() {
            let (s, c) = self.yaw.sin_cos();
            let (sp, cp) = self.pitch.sin_cos();
            // Se gira alrededor de un punto un poco por delante de los ojos.
            let ahead = 2.0;
            let [x, y, z] = (head + vec3(-s * cp, -sp, -c * cp) * ahead).to_array();
            orbit.follow([x, y, z, ahead, self.yaw, self.pitch]);
            return orbit;
        }
        let [x, y, z] = head.to_array();
        orbit.follow([x, y, z, self.distance, self.yaw, self.pitch]);
        let eye = orbit.camera().eye;
        let part = clear([x, y, z], eye.to_array(), &obstacles(&self.now, &self.ground, &{
            let mut own = self.own();
            own.extend(&self.airy);
            own
        }));
        // Se acerca de golpe, para no ver el interior de nada, y se aleja despacio.
        let free = if part < 1.0 { (self.distance * part * 0.92).max(height * 0.2) } else { self.distance };
        self.near = if free < self.near { free } else { self.near + (free - self.near) * (1.0 - (-seconds * 5.0).exp()) };
        orbit.follow([x, y, z, self.near, self.yaw, self.pitch]);
        orbit
    }

    /// Ajusta el tamaño del dibujo a lo que da el ordenador.
    fn pace(&mut self, time: f32) {
        self.cost = if self.cost == 0.0 { time } else { self.cost * 0.85 + time * 0.15 };
        // Cambia a pasos, y tras cada uno se mide otra vez, para que no se note.
        let new = if self.cost > COST.0 { self.detail * 0.88 } else if self.cost < COST.1 { self.detail * 1.1 } else { return };
        let new = new.clamp(LEAST, 1.0);
        self.cost = if new == self.detail { self.cost } else { self.cost * (new / self.detail).powi(2) };
        self.detail = new;
    }

    /// Lo que se ve de la explicación de las teclas.
    fn hint(&self) -> f32 {
        (8.0 - self.time).max(0.0)
    }
}

impl Editor {
    /// Guarda la escena como un programa que solo juega, desde donde se está mirando.
    pub fn export_game(&mut self, path: &Path) {
        let selected = self.document.selected();
        let hero = self.document.selection().filter(|_| selected.len() == 1).map(|id| id.0);
        self.commit_code();
        let mut package = Package { scene: self.document.scene.clone(), hero, camera: self.main_orbit().values(), program: Vec::new() };
        let sources = script::collect(&package.scene).0;
        if !sources.is_empty() {
            let program = script::build(&sources, false).and_then(|p| std::fs::read(p).map_err(|e| vec![Fault { text: e.to_string(), ..Fault::default() }]));
            match program {
                Ok(program) => package.program = program,
                Err(faults) => return self.show_faults(&sources, faults),
            }
            script::seal(&mut package.scene);
        }
        self.message = match package::write(&package, path) {
            Ok(()) => format!("Juego guardado: {}. Se abre sin Edilpir", path.display()),
            Err(error) => error,
        };
    }

    /// Un editor que solo enseña un juego.
    pub fn playing(package: Package) -> Editor {
        let mut editor = Editor::new(package.scene);
        editor.alone = true;
        editor.path = std::env::current_exe().ok();
        editor.orbit.follow(package.camera);
        editor.document.select(package.hero.map(ObjectId));
        let sources = script::collect(&editor.document.scene).0;
        let program = if package.program.is_empty() { Ok(None) } else { script::unpack(&package.program).map(|p| Some((p, sources))) };
        let program = program.unwrap_or_else(|error| {
            editor.message = error;
            None
        });
        editor.begin_game(program);
        editor
    }

    /// Empieza a jugar con la escena tal y como está, en cuanto sus scripts estén listos.
    pub(super) fn start_game(&mut self) -> Option<Request> {
        if self.game.is_some() {
            return None;
        }
        self.commit_code();
        let sources = script::collect(&self.document.scene).0;
        if sources.is_empty() || self.code.refused {
            self.begin_game(None);
            return None;
        }
        // Lo que trae un proyecto de otra persona no se ejecuta sin preguntar.
        if !self.code.trusts(&sources) {
            return Some(Request::RunScripts);
        }
        self.prepare(sources);
        None
    }

    /// Lo que se ha contestado sobre los scripts del proyecto.
    pub fn allow_scripts(&mut self, yes: bool) {
        self.code.refused = !yes;
        if yes {
            let sources = script::collect(&self.document.scene).0;
            self.code.trust(&sources);
        }
        self.start_game();
    }

    pub(super) fn begin_game(&mut self, program: Option<(PathBuf, Vec<Source>)>) {
        if self.game.is_some() {
            return;
        }
        self.finish_naming();
        self.finish_modal(false);
        self.end_stroke(true);
        if self.edit.is_some() || self.is_shaping() {
            self.message = "Para jugar, vuelve antes al modo objeto".into();
            return;
        }
        (self.press, self.knife, self.box_armed) = (None, None, false);
        self.strip.playing = None;
        self.player = None;
        let mut chosen: Vec<ObjectId> = self.document.selected().into_iter().collect();
        chosen.sort_unstable();
        let mut scene = self.document.scene.clone();
        scene.pose(0.0);
        let base = scene.clone();
        self.resolve_links(&mut scene);
        let mut game = Game::new((base, scene), chosen, *self.main_orbit(), &self.pool);
        if let Err(error) = game.begin_scripts(program) {
            self.message = error;
        }
        self.document.select(None);
        self.shell.menu = Menu::None;
        self.game = Some(Box::new(game));
    }

    pub(super) fn stop_game(&mut self) {
        let Some(mut game) = self.game.take() else { return };
        self.code.notes = game.last_notes();
        self.document.select_all(game.chosen);
        // Lo que se veía era otra escena.
        self.in_each(|e, _| (e.shown, e.soft) = (None, Soft::default()));
        self.live.stale = true;
        self.last_press = None;
        self.message = "De vuelta en el editor: la escena está como la dejaste".into();
    }

    pub(super) fn is_captured(&self) -> bool {
        self.game.as_ref().is_some_and(|g| !g.paused)
    }

    pub(super) fn play_event(&mut self, event: Event) -> Option<Request> {
        let game = self.game.as_mut()?;
        match event {
            Event::Key(Key::Escape, _) if self.alone => return Some(Request::Close),
            Event::Key(Key::F5, _) if self.alone => {}
            Event::Key(Key::Escape | Key::F5, _) => self.stop_game(),
            Event::Key(Key::Char('R'), _) => {
                // Los scripts siguen compilados: empieza en el acto.
                let coded = game.coded.take().and_then(|c| c.program());
                self.stop_game();
                self.begin_game(coded);
            }
            Event::Key(key, _) => {
                if !game.held.contains(&key) {
                    game.held.push(key);
                    if let Some(coded) = &mut game.coded {
                        coded.key(key);
                    }
                    if key == Key::Space {
                        game.jump = EAGER;
                    }
                }
            }
            Event::KeyUp(key) => game.held.retain(|&k| k != key),
            Event::Turn { dx, dy } if !game.paused => {
                game.yaw = (game.yaw - dx as f32 * TURN) % TAU;
                if let Some(coded) = &mut game.coded {
                    coded.turn(dx as f32, dy as f32);
                }
                let range = if game.hero.is_some() { (-0.6, 1.35) } else { (-1.5, 1.5) };
                game.pitch = (game.pitch + dy as f32 * TURN).clamp(range.0, range.1);
            }
            Event::Wheel(steps, _) => {
                let height = game.walker.height;
                game.distance = (game.distance * 0.88f32.powf(steps)).clamp(height * 0.8, height * 12.0);
            }
            Event::Blur => {
                game.held.clear();
                if let Some(coded) = &mut game.coded {
                    coded.press(false);
                }
                game.paused = true;
            }
            Event::MouseDown { .. } if game.paused => (game.paused, game.last) = (false, Instant::now()),
            Event::MouseDown { button: Button::Left, .. } => _ = game.coded.as_mut().map(|c| c.press(true)),
            Event::MouseUp { button: Button::Left, .. } => _ = game.coded.as_mut().map(|c| c.press(false)),
            Event::CloseRequested => {
                if !self.alone {
                    self.stop_game();
                }
                return Some(Request::Close);
            }
            _ => {}
        }
        None
    }

    /// Dibuja la partida en toda la ventana. Devuelve si hay que seguir.
    pub(super) fn draw_game(&mut self, width: usize, height: usize) -> bool {
        let Some(mut game) = self.game.take() else { return false };
        let since = game.last.elapsed();
        if !game.paused {
            std::thread::sleep(PACE.saturating_sub(since));
        }
        let seconds = if game.paused { 0.0 } else { game.last.elapsed().as_secs_f32().min(0.1) };
        game.last = Instant::now();
        if seconds > 0.0 {
            game.advance(seconds);
            if !self.alone
                && let Some(fault) = game.fault.take()
            {
                // De vuelta al editor, en la línea que ha fallado.
                let sources = script::collect(&self.document.scene).0;
                self.game = Some(game);
                self.stop_game();
                self.show_faults(&sources, vec![fault]);
                return true;
            }
            self.resolve_links(&mut game.now);
        }
        let orbit = game.look(seconds);
        let whole = Rect::new(0, 0, width as i32, height as i32);
        let (style, live, grid) = (self.style, self.is_live, self.taste.grid);
        (self.style, self.is_live) = (Style::Material, false);
        self.taste.grid = grid && game.bare;
        let small = [width, height].map(|v| ((v as f32 * game.detail).ceil() as usize).min(v));
        let small_area = Rect::new(0, 0, small[0] as i32, small[1] as i32);
        self.frame.clear();
        self.frame.resize(width * height, 0);
        let mut time = 0.0;
        self.in_main(|e| {
            let own = (std::mem::replace(&mut e.orbit, orbit), std::mem::replace(&mut e.area, small_area));
            time = e.draw_view(&game.now, false).1;
            (e.orbit, e.area) = own;
            if small == [width, height] {
                e.frame.copy_from_slice(e.view.pixels());
            } else {
                fit(e.view.pixels(), small, &mut e.frame, [width, height]);
            }
        });
        // Quieta se repite para que quede suave, y eso cuesta más.
        if self.soft.count == 0 && seconds > 0.0 {
            game.pace(time);
        }
        (self.style, self.is_live, self.taste.grid) = (style, live, grid);

        let figures = if self.taste.figures { format!("{time:.1} ms · {:.0} imágenes por segundo", 1.0 / seconds.max(1e-3)) } else { String::new() };
        let mut frame = std::mem::take(&mut self.frame);
        let mut ui = Ui::new(Canvas::new(&mut frame, width, height), &self.font, &mut self.input);
        let text = panels::Text::from(&*figures);
        // En un juego exportado los scripts se paran y se sigue sin ellos.
        let fault = game.fault.as_ref().map(|f| format!("Un script ha fallado: {}", f.text));
        let (said, left) = game.coded.as_ref().map_or(("", 0.0), |c| c.said());
        let (said, left) = fault.as_deref().map_or((said, left), |f| (f, 4.0));
        let board = Board { seen: if game.board.won { 0.0 } else { game.hint() }, paused: game.paused, alone: self.alone, said: said.into(), left, ..game.board };
        // SAFETY: el texto, el marcador y el rectángulo viven durante la llamada.
        ui.native(|ui| unsafe { edilpir_play_overlay(ui, &whole, &board, &text) });
        self.input.end_frame();
        self.frame = frame;
        let again = !game.paused;
        self.game = Some(game);
        again
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::cube;

    fn none() -> Modifiers {
        Modifiers::default()
    }

    /// Un suelo, un personaje y, a tres metros, una caja que se puede empujar.
    fn stage() -> (Editor, ObjectId, ObjectId) {
        let mut scene = crate::new_scene();
        scene.add("Suelo", Arc::new(edilpir_geometry::plane(20.0)), false).physics = Physics::new(PhysicsKind::Wall);
        let hero = scene.add("Personaje", Arc::new(cube(1.0)), false);
        hero.transform.position = vec3(0.0, 0.5, 0.0);
        hero.transform.scale = vec3(0.6, 1.6, 0.6);
        hero.transform.position.y = 0.8;
        let hero = hero.id;
        let block = scene.add("Caja", Arc::new(cube(0.8)), false);
        block.transform.position = vec3(0.0, 0.4, -3.0);
        block.physics = Physics::new(PhysicsKind::Solid);
        let block = block.id;
        (Editor::new(scene), hero, block)
    }

    /// Unos segundos de partida sin esperarlos.
    fn run(e: &mut Editor, seconds: f32) {
        let mut game = e.game.take().unwrap();
        for _ in 0..(seconds * 60.0) as u32 {
            game.advance(1.0 / 60.0);
        }
        e.game = Some(game);
    }

    #[test]
    fn the_hero_walks_pushes_jumps_and_nothing_is_kept() {
        let (mut e, hero, block) = stage();
        e.document.select(Some(hero));
        let before = e.document.scene.clone();
        assert!(e.pointer() != Pointer::Hidden);
        e.event(Event::Key(Key::F5, none()));
        assert!(e.pointer() == Pointer::Hidden);
        let at = |e: &Editor, id| e.game.as_ref().unwrap().now.get(id).unwrap().transform;
        run(&mut e, 0.5);
        assert!(at(&e, hero).position.y > 0.79 && at(&e, hero).position.y < 0.83, "{:?}", at(&e, hero));
        // La cámara mira hacia -Z.
        e.game.as_mut().unwrap().yaw = 0.0;
        e.event(Event::Key(Key::Char('W'), none()));
        run(&mut e, 1.5);
        assert!(at(&e, hero).position.z < -2.0);
        assert!(at(&e, block).position.z < -3.3, "no la ha empujado: {:?}", at(&e, block));
        assert!(at(&e, hero).position.z > at(&e, block).position.z + 0.5, "la atraviesa");
        // De espaldas a la cámara: lo que era su frente mira ahora a -Z.
        let front = at(&e, hero).matrix().vector(vec3(0.0, 0.0, 1.0));
        assert!(front.z < -0.5, "{front:?}");
        e.event(Event::KeyUp(Key::Char('W')));
        run(&mut e, 0.5);
        e.event(Event::Key(Key::Space, none()));
        let mut top: f32 = 0.0;
        for _ in 0..12 {
            run(&mut e, 0.05);
            top = top.max(at(&e, hero).position.y);
        }
        assert!((1.6..2.0).contains(&top), "{top}");
        // Se dibuja en toda la ventana, y al salir todo está como estaba.
        assert!(e.draw(400, 300, 1.0).1);
        e.event(Event::Key(Key::Escape, none()));
        assert!(e.game.is_none() && e.document.scene == before && e.document.selection() == Some(hero));
        assert!(!e.document.undo() && e.pointer() != Pointer::Hidden);
        e.draw(400, 300, 1.0);
    }

    #[test]
    fn a_game_without_programming() {
        let mut scene = crate::new_scene();
        scene.add("Suelo", Arc::new(edilpir_geometry::plane(20.0)), false);
        let mut add = |at: Vec3, size: Vec3, kind: RoleKind| {
            let o = scene.add("Cosa", Arc::new(cube(1.0)), false);
            (o.transform.position, o.transform.scale, o.role) = (at, size, Role::new(kind));
            o.id
        };
        let hero = add(vec3(0.0, 0.8, 0.0), vec3(0.6, 1.6, 0.6), RoleKind::None);
        let coin = add(vec3(0.0, 0.8, -2.0), Vec3::ONE * 0.4, RoleKind::Treasure);
        let part = add(vec3(0.0, 1.3, -2.0), Vec3::ONE * 0.2, RoleKind::None);
        add(vec3(0.0, 0.5, -4.0), vec3(3.0, 1.0, 0.2), RoleKind::Danger);
        add(vec3(3.0, 0.05, 0.0), vec3(1.0, 0.1, 1.0), RoleKind::Spring);
        let lift = add(vec3(-4.0, 0.05, 0.0), vec3(2.0, 0.1, 2.0), RoleKind::Shuttle);
        add(vec3(0.0, 1.0, 5.0), vec3(1.0, 2.0, 1.0), RoleKind::Goal);
        scene.set_parent(part, Some(coin));
        // Los papeles se guardan en el archivo.
        let path = std::env::temp_dir().join(format!("edilpir-papeles-{}.edil", std::process::id()));
        edilpir_scene::save(&scene, &path).unwrap();
        let back = edilpir_scene::load(&path);
        std::fs::remove_file(&path).unwrap();
        assert!(back.unwrap().get(lift).unwrap().role == Role::new(RoleKind::Shuttle));

        let mut e = Editor::new(scene);
        e.document.select(Some(hero));
        e.start_game();
        e.game.as_mut().unwrap().yaw = 0.0;
        run(&mut e, 0.3);
        e.event(Event::Key(Key::Char('W'), none()));
        run(&mut e, 0.8);
        let g = e.game.as_mut().unwrap();
        assert_eq!((g.board.found, g.board.total, g.board.won), (1, 1, false));
        assert!(g.now.get(coin).unwrap().hidden && g.now.get(part).unwrap().hidden);
        // El peligro lo devuelve al principio.
        let mut falls = 0;
        for _ in 0..20 {
            run(&mut e, 0.05);
            falls = falls.max(e.game.as_ref().unwrap().board.falls);
            if falls > 0 {
                break;
            }
        }
        e.event(Event::KeyUp(Key::Char('W')));
        let g = e.game.as_mut().unwrap();
        assert!(falls == 1 && g.walker.feet[2] > -0.5 && g.board.found == 1);
        // El trampolín lo sube tres metros.
        g.walker.feet = [3.0, 0.3, 0.0];
        let mut top: f32 = 0.0;
        for _ in 0..30 {
            run(&mut e, 0.05);
            top = top.max(e.game.as_ref().unwrap().walker.feet[1]);
        }
        assert!((2.8..3.4).contains(&top), "{top}");
        // La plataforma se lo lleva encima.
        let g = e.game.as_mut().unwrap();
        let x = |g: &Game| g.now.get(lift).unwrap().transform.position.x;
        (g.walker.feet, g.walker.velocity) = ([x(g), 0.15, 0.0], [0.0; 3]);
        // Primero, que aterrice.
        run(&mut e, 0.3);
        let away = |g: &Game| x(g) - g.walker.feet[0];
        let g = e.game.as_ref().unwrap();
        let (before, last) = (x(g), away(g));
        run(&mut e, 0.7);
        let g = e.game.as_mut().unwrap();
        assert!((x(g) - before).abs() > 0.3 && (away(g) - last).abs() < 0.02, "{} {:?}", x(g), g.walker.feet);
        g.walker.feet = [0.0, 0.0, 4.3];
        run(&mut e, 0.1);
        assert!(e.game.as_ref().unwrap().board.won);
        e.draw(500, 300, 1.0);
        e.event(Event::Key(Key::Char('R'), none()));
        let g = e.game.as_ref().unwrap();
        assert!(!g.board.won && g.board.found == 0 && g.hero.is_some());
    }

    #[test]
    fn an_exported_game_has_no_editor() {
        let (e, hero, _) = stage();
        let scene = e.document.scene.clone();
        let mut e = Editor::playing(Package { scene, hero: Some(hero.0), camera: [0.0, 1.0, 0.0, 6.0, 0.5, 0.3], program: Vec::new() });
        assert!(e.is_captured() && e.game.as_ref().unwrap().yaw == 0.5 && e.game.as_ref().unwrap().hero.is_some());
        e.event(Event::Key(Key::F5, none()));
        e.event(Event::Key(Key::Char('R'), none()));
        e.draw(300, 200, 1.0);
        assert!(e.game.is_some() && !e.document.has_unsaved_changes());
        assert_eq!(e.event(Event::Key(Key::Escape, none())), Some(Request::Close));
        // Un número que no existe no es de nadie: se juega por los ojos.
        let e = Editor::playing(Package { scene: Scene::default(), hero: Some(77), camera: [0.0; 6], program: Vec::new() });
        assert!(e.game.as_ref().unwrap().hero.is_none());
    }

    #[test]
    fn with_nothing_chosen_it_is_seen_from_its_eyes_and_pauses_when_left() {
        let (mut e, ..) = stage();
        e.start_game();
        let game = e.game.as_ref().unwrap();
        assert!(game.hero.is_none() && !game.bare && game.walker.feet[1].abs() < 0.05);
        e.event(Event::Turn { dx: 100, dy: 5000 });
        run(&mut e, 0.1);
        let game = e.game.as_mut().unwrap();
        let camera = game.look(0.1).camera();
        assert!((camera.eye.y - TALL * 0.92).abs() < 0.05 && camera.forward.y < -0.99);
        e.event(Event::Key(Key::Char('D'), none()));
        e.event(Event::Blur);
        assert!(e.pointer() != Pointer::Hidden && e.game.as_ref().unwrap().held.is_empty());
        assert!(!e.draw(300, 200, 1.0).1);
        e.event(Event::MouseDown { button: Button::Left, x: 5, y: 5, modifiers: none() });
        assert!(e.pointer() == Pointer::Hidden);
        assert_eq!(e.event(Event::CloseRequested), Some(Request::Close));
        assert!(e.game.is_none());
        // Una escena vacía tampoco da problemas.
        let mut e = Editor::new(Scene::default());
        e.start_game();
        run(&mut e, 0.5);
        assert!(e.game.as_ref().unwrap().bare);
        e.draw(1, 1, 1.0);
        e.draw(300, 200, 1.0);
    }
}
