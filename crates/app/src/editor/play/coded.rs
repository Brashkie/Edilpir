//! Los scripts y los nodos de los objetos durante una partida: qué se les cuenta en cada imagen
//! y qué pasa con lo que piden.

use super::*;
use crate::script::{Ask, Host, Moment, Named, Seen, collect};
use edilpir_kernels::behave::{Behavior, KEYS, View};
use std::collections::HashMap;

/// Segundos que se lee un mensaje.
const READ: f32 = 4.0;

/// Las teclas que no son letras, como en `edilpir.h`.
fn code(key: Key) -> Option<u32> {
    Some(match key {
        Key::Char(c) | Key::Pad(c) => c as u32,
        Key::Space => ' ' as u32,
        Key::Enter => 256,
        Key::Shift => 257,
        Key::Up => 258,
        Key::Down => 259,
        Key::Left => 260,
        Key::Right => 261,
        _ => return None,
    })
}
const BUTTON: u32 = 262;

/// Más deprisa, en metros por segundo, mover un cuerpo es llevarlo de un sitio a otro.
const RUSH: f32 = 30.0;
/// Objetos que puede llegar a haber.
const CROWD: usize = 20_000;

/// El programa de los scripts.
struct Running {
    host: Host,
    program: PathBuf,
    sources: Vec<Source>,
}

/// Lo que manda en los objetos y lo que hay que recordar de lo que ha pedido.
#[derive(Default)]
pub(super) struct Coded {
    running: Option<Running>,
    /// Los que tienen script, y cuál.
    ids: HashMap<ObjectId, usize>,
    /// Los que tienen nodos, si son una copia y cómo son ellos mismos.
    minds: Vec<(ObjectId, bool, Behavior)>,
    /// Dónde estaban al empezar los que tienen nodos.
    starts: HashMap<ObjectId, Transform>,
    /// Los que los scripts aún no saben que existen.
    fresh: Vec<Named>,
    /// Dónde han puesto lo que han movido.
    placed: HashMap<ObjectId, Transform>,
    /// Los que conoce, y cómo se le contó que estaban.
    sent: HashMap<ObjectId, Seen>,
    touching: HashSet<ObjectId>,
    /// Lo pulsado desde la última imagen, aunque ya se haya soltado.
    tapped: Vec<u32>,
    button: bool,
    turned: [f32; 2],
    said: (String, f32),
    pub notes: Vec<String>,
}

/// Lo que se deja para cuando se hayan oído todas las peticiones.
#[derive(Default)]
struct After {
    families: Vec<(ObjectId, ObjectId)>,
    removed: HashSet<ObjectId>,
    /// Copias que aún no están en la física, y lo que se les ha empujado.
    born: Vec<(ObjectId, Vec3)>,
    /// Cuerpos con física que se han movido poco a poco.
    led: HashMap<ObjectId, [f32; 6]>,
    moved: bool,
}

fn pose(t: &Transform) -> [f32; 9] {
    let [a, b, c] = [t.position, t.rotation, t.scale].map(Vec3::to_array);
    [a[0], a[1], a[2], b[0], b[1], b[2], c[0], c[1], c[2]]
}

fn transform([a, b, c, d, e, f, g, h, i]: [f32; 9]) -> Transform {
    Transform { position: vec3(a, b, c), rotation: vec3(d, e, f), scale: vec3(g, h, i) }
}

impl Coded {
    /// Con lo que se ha puesto en marcha, para repetirlo.
    pub fn program(self) -> Option<(PathBuf, Vec<Source>)> {
        self.running.map(|r| (r.program, r.sources))
    }

    /// Un bit por cada tecla de los nodos.
    fn keys(&self, held: &[Key]) -> u32 {
        let down: Vec<u32> = held.iter().filter_map(|k| code(*k)).chain(self.button.then_some(BUTTON)).chain(self.tapped.iter().copied()).collect();
        KEYS.iter().enumerate().filter(|(_, k)| down.contains(k)).fold(0, |bits, (i, _)| bits | 1 << i)
    }

    pub fn key(&mut self, key: Key) {
        self.tapped.extend(code(key));
    }

    pub fn press(&mut self, down: bool) {
        self.button = down;
        if down {
            self.tapped.push(BUTTON);
        }
    }

    pub fn turn(&mut self, dx: f32, dy: f32) {
        (self.turned[0], self.turned[1]) = (self.turned[0] + dx, self.turned[1] + dy);
    }

    /// Lo que se lee en pantalla, y cuánto le queda.
    pub fn said(&self) -> (&str, f32) {
        (&self.said.0, self.said.1)
    }

    pub fn kept(&self) -> impl Iterator<Item = (&ObjectId, &Transform)> {
        self.placed.iter()
    }

    pub fn led(&self) -> impl Iterator<Item = ObjectId> {
        self.placed.keys().copied()
    }
}

impl Game {
    /// Pone en marcha los nodos y los scripts de la escena.
    pub(super) fn begin_scripts(&mut self, program: Option<(PathBuf, Vec<Source>)>) -> Result<(), String> {
        let minds: Vec<_> = self.base.objects.iter().filter_map(|o| Some((o.id, false, Behavior::new(o.acts())?))).collect();
        if program.is_none() && minds.is_empty() {
            return Ok(());
        }
        let starts = minds.iter().filter_map(|m| Some((m.0, self.now.get(m.0)?.transform))).collect();
        let mut coded = Coded { minds, starts, ..Coded::default() };
        let mut failed = None;
        if let Some((program, sources)) = program {
            let which = collect(&self.base).1;
            let mut named: Vec<Named> = self.base.objects.iter().zip(&which).map(|(o, &script)| Named { id: o.id.0, script, name: o.name.to_string() }).collect();
            if self.hero.is_none() {
                named.push(Named { id: self.pusher.0, script: None, name: "Jugador".into() });
            }
            match Host::start(&program, &named) {
                Ok(host) => {
                    coded.ids = self.base.objects.iter().zip(&which).filter_map(|(o, w)| Some((o.id, (*w)?))).collect();
                    coded.sent = named.iter().map(|n| (ObjectId(n.id), Seen { id: u32::MAX, ..Seen::default() })).collect();
                    coded.running = Some(Running { host, program, sources });
                }
                Err(error) => failed = Some(error),
            }
        }
        self.coded = Some(Box::new(coded));
        failed.map_or(Ok(()), Err)
    }

    /// Lo que han escrito los scripts, que se lee al volver.
    pub(super) fn last_notes(&mut self) -> Vec<String> {
        self.coded.as_mut().map_or_else(|| std::mem::take(&mut self.notes), |c| std::mem::take(&mut c.notes))
    }

    /// Pone lo que han movido donde lo dejaron.
    pub(super) fn set_placed(&mut self) {
        let Some(coded) = self.coded.take() else { return };
        if !coded.placed.is_empty() {
            self.seat_placed(&coded);
        }
        self.coded = Some(coded);
    }

    fn seat_placed(&mut self, coded: &Coded) {
        for (id, place) in &coded.placed {
            if let Some(o) = self.now.get_mut(*id).filter(|o| o.transform != *place) {
                o.transform = *place;
            }
        }
        self.now.follow();
        // Los hijos que ellos mismos han movido no siguen a su padre.
        for (id, place) in &coded.placed {
            if let Some(o) = self.now.get_mut(*id).filter(|o| o.parent().is_some()) {
                o.transform = *place;
            }
        }
    }

    fn player(&self) -> ObjectId {
        self.hero.as_ref().map_or(self.pusher, |h| h.id)
    }

    /// Lo que ha cambiado desde la última vez.
    fn news(&self, coded: &mut Coded) -> Vec<Seen> {
        let mut news = Vec::new();
        let mut tell = |seen: Seen| {
            if let Some(old) = coded.sent.get_mut(&ObjectId(seen.id))
                && *old != seen
            {
                *old = seen;
                news.push(seen);
            }
        };
        for o in &self.now.objects {
            let (low, high) = Scene::bounds([o]).unwrap_or((o.transform.position, o.transform.position));
            tell(Seen { id: o.id.0, flags: o.hidden as u32, pose: pose(&o.transform), low: low.to_array(), high: high.to_array() });
        }
        if self.hero.is_none() {
            let w = &self.walker;
            let [x, y, z] = w.feet;
            // El centro de su cuerpo, que mira adonde la cámara.
            let place = Transform { position: vec3(x, y + w.height * 0.5, z), rotation: vec3(0.0, self.yaw + std::f32::consts::PI, 0.0), scale: Vec3::ONE };
            let low = [x - w.radius, y, z - w.radius];
            tell(Seen { id: self.pusher.0, flags: 0, pose: pose(&place), low, high: [x + w.radius, y + w.height, z + w.radius] });
        }
        news
    }

    /// Les toca a los scripts y a los nodos, y se hace lo que pidan.
    pub(super) fn run_scripts(&mut self, seconds: f32) -> Result<(), Fault> {
        let Some(mut coded) = self.coded.take() else { return Ok(()) };
        coded.said.1 = (coded.said.1 - seconds).max(0.0);
        let reach = self.walker.height * 0.03;
        let mut touching = HashSet::new();
        for &id in coded.ids.keys().chain(coded.minds.iter().map(|m| &m.0)) {
            if Some(id) != self.hero.as_ref().map(|h| h.id)
                && self.now.get(id).is_some_and(|o| !o.hidden)
                && !touching.contains(&id)
                && self.walker.touches(&only(&self.now, &self.with_parts(id)), reach)
            {
                touching.insert(id);
            }
        }
        let mut after = After::default();
        let heard = self.hear(&mut coded, &touching, seconds, &mut after);
        coded.touching = touching;
        if heard.is_ok() {
            self.think(&mut coded, seconds, &mut after);
        }
        coded.tapped.clear();
        coded.turned = [0.0; 2];
        if let Err(fault) = heard {
            self.notes = std::mem::take(&mut coded.notes);
            // Los nodos siguen sin ellos.
            (coded.running, coded.ids) = (None, HashMap::new());
            self.coded = Some(coded).filter(|c| !c.minds.is_empty());
            return Err(fault);
        }
        self.settle(&mut coded, after, seconds);
        self.coded = Some(coded);
        Ok(())
    }

    /// Una imagen de los scripts.
    fn hear(&mut self, coded: &mut Coded, touching: &HashSet<ObjectId>, seconds: f32, after: &mut After) -> Result<(), Fault> {
        let Some(mut running) = coded.running.take() else { return Ok(()) };
        let mut touched: Vec<u32> = touching.difference(&coded.touching).map(|id| id.0).collect();
        touched.sort_unstable();
        let mut keys: Vec<u32> = self.held.iter().filter_map(|k| code(*k)).chain(coded.button.then_some(BUTTON)).collect();
        keys.extend(&coded.tapped);
        let moment = Moment {
            fresh: std::mem::take(&mut coded.fresh),
            seconds,
            time: self.time,
            next: self.base.next_id().0,
            player: self.player().0,
            grounded: self.walker.grounded,
            turned: coded.turned,
            points: self.board.points,
            keys,
            seen: self.news(coded),
            touched,
        };
        let asked = {
            let look = self.looker(|id| coded.ids.contains_key(&id));
            running.host.step(&moment, look, &running.sources)
        };
        coded.notes.extend(running.host.notes());
        coded.running = Some(running);
        for ask in asked? {
            self.apply(coded, ask, after);
        }
        Ok(())
    }

    /// Para saber si se puede ir de un sitio a otro. Ni quien juega ni los que están en los
    /// extremos se tapan a sí mismos.
    fn looker(&self, may: impl Fn(ObjectId) -> bool) -> impl Fn([f32; 3], [f32; 3]) -> bool {
        let (now, ground, own) = (&self.now, &self.ground, self.own());
        let some = now.objects.iter().filter(|o| may(o.id));
        let boxes: Vec<(ObjectId, Vec3, Vec3)> = some.filter_map(|o| Scene::bounds([o]).map(|(low, high)| (o.id, low, high))).collect();
        move |from, to| {
            let mut skip = own.clone();
            let within = |p: [f32; 3], low: Vec3, high: Vec3| (0..3).all(|k| p[k] >= low.to_array()[k] && p[k] <= high.to_array()[k]);
            skip.extend(boxes.iter().filter(|(_, low, high)| within(from, *low, *high) || within(to, *low, *high)).map(|b| b.0));
            clear(from, to, &obstacles(now, ground, &skip)) > 0.97
        }
    }

    /// Una imagen de los que tienen nodos.
    fn think(&mut self, coded: &mut Coded, seconds: f32, after: &mut After) {
        let mut minds = std::mem::take(&mut coded.minds);
        let keys = coded.keys(&self.held);
        let middle = Vec3::from_array(self.walker.feet) + Vec3::Y * (self.walker.height * 0.5);
        let player = self.hero.as_ref().and_then(|h| self.now.get(h.id)).map_or(middle, |o| o.transform.position);
        let facing = if self.hero.is_some() { self.facing } else { self.yaw + std::f32::consts::PI };
        for (id, copied, mind) in &mut minds {
            let id = *id;
            let (Some(o), Some(start)) = (self.now.get(id), coded.starts.get(&id).copied()) else { continue };
            let at = o.transform;
            let seen = mind.looks && self.looker(|other| other == id)(at.position.to_array(), middle.to_array());
            let view = View {
                seconds,
                time: self.time,
                points: self.board.points,
                start: pose(&start),
                pose: pose(&at),
                player: player.to_array(),
                facing,
                keys,
                touching: coded.touching.contains(&id),
                seen,
                copied: *copied,
                seed: (id.0 << 12) ^ (self.time * 1000.0) as u32,
            };
            let w = mind.run(&view);
            let mut ask = |ask| self.apply(coded, ask, after);
            match w.moved {
                1 => ask(Ask::Lead(id.0, w.pose, w.delta)),
                2 => ask(Ask::Place(id.0, w.pose)),
                _ => {}
            }
            if w.push != [0.0; 3] {
                ask(Ask::Push(id.0, w.push));
            }
            match w.show {
                1 | 2 => ask(Ask::Show(id.0, w.show == 1)),
                3 => ask(Ask::Remove(id.0)),
                _ => {}
            }
            if w.points != 0.0 {
                ask(Ask::Points(w.points));
            }
            match w.finish {
                1 => ask(Ask::Win),
                2 => ask(Ask::Lose),
                _ => {}
            }
            if w.paint == 1 {
                ask(Ask::Paint(id.0, w.color));
                ask(Ask::Glow(id.0, w.glow));
            }
            if w.shove != [0.0; 3] {
                let by = Vec3::from_array(w.shove);
                self.walker.velocity = (Vec3::from_array(self.walker.velocity) + by).to_array();
                self.walker.grounded &= by.y <= 0.0;
            }
            if w.paint == 2 {
                // Los nodos no cambian el documento, que sabe cómo era.
                if let Some((color, glow)) = self.first.get(&id) {
                    let (color, glow) = (*color, *glow);
                    self.in_all(id, |o| (o.material.color, o.material.emission) = (color, glow));
                }
            }
            match w.sound {
                1 => self.beep(w.beep[0], w.beep[1]),
                2 => self.play(COIN),
                3 => self.play(LEAPING),
                4 => self.play(HURT),
                _ => {}
            }
            if w.say > 0 {
                let name = self.base.get(id).map_or(String::new(), |o| o.name.to_string());
                let text = ["", "¡Bien!", "¡Cuidado!", "¡Te pillé!"].get(w.say as usize - 1).map_or_else(|| format!("{}", w.number), |t| (*t).to_owned());
                coded.said = (if w.say == 1 { name } else { text }, READ);
            }
            if w.copy > 0
                && let Some(new) = self.copy(coded, id, after)
            {
                after.families.push((id, new));
                if w.copy == 2 {
                    let there = Transform { position: player, rotation: vec3(0.0, facing, 0.0), ..start };
                    self.place(coded, new, there, after);
                }
                // El molde puede estar oculto.
                self.in_all(new, |o| o.hidden = false);
            }
        }
        // Las copias que han aparecido mientras tanto están en la lista nueva.
        minds.append(&mut coded.minds);
        coded.minds = minds;
    }

    /// Hace lo que se pide, o lo apunta para el final.
    fn apply(&mut self, coded: &mut Coded, ask: Ask, after: &mut After) {
        match ask {
            Ask::Place(id, to) => self.place(coded, ObjectId(id), transform(to), after),
            Ask::Lead(id, to, by) => {
                let id = ObjectId(id);
                if self.simulation.as_ref().is_some_and(|s| s.leads(id)) {
                    after.led.entry(id).or_default().iter_mut().zip(by).for_each(|(sum, v)| *sum += v);
                } else {
                    self.place(coded, id, transform(to), after);
                }
            }
            Ask::Show(id, on) => self.in_all(ObjectId(id), |o| o.hidden = !on),
            Ask::Paint(id, color) => {
                self.remember(ObjectId(id));
                self.in_all(ObjectId(id), |o| o.material.color = color);
            }
            Ask::Glow(id, by) => {
                self.remember(ObjectId(id));
                self.in_all(ObjectId(id), |o| o.material.emission = by);
            }
            Ask::Copy(of, id) => {
                let (of, id) = (ObjectId(of), ObjectId(id));
                if self.copy(coded, of, after) == Some(id) {
                    // Ese ya lo conocen: lo han pedido ellos.
                    coded.fresh.retain(|n| n.id != id.0);
                    after.families.push((of, id));
                }
            }
            Ask::Remove(id) => _ = after.removed.insert(ObjectId(id)),
            Ask::Jump(height) => {
                self.walker.velocity[1] = (2.0 * self.base.world.gravity.max(0.0) * height).sqrt();
                (self.walker.grounded, self.walker.air) = (false, 1.0);
            }
            Ask::Push(id, by) => {
                let (id, by) = (ObjectId(id), Vec3::from_array(by));
                if id == self.player() {
                    self.walker.velocity = (Vec3::from_array(self.walker.velocity) + by).to_array();
                    self.walker.grounded &= by.y <= 0.0;
                } else if let Some(new) = after.born.iter_mut().find(|b| b.0 == id) {
                    new.1 += by;
                } else if let Some(simulation) = &mut self.simulation {
                    simulation.kick(id, by);
                }
            }
            Ask::Points(more) => self.board.points += more,
            Ask::Win => self.win(),
            Ask::Lose => self.fall(),
            Ask::Beep(hertz, seconds) => self.beep(hertz, seconds),
            Ask::Say(text) => coded.said = (text, READ),
            Ask::Note(text) => coded.notes.push(text),
        }
    }

    /// Apunta cómo era, para poder devolvérselo.
    fn remember(&mut self, id: ObjectId) {
        if let Some(o) = self.base.get(id) {
            self.first.entry(id).or_insert((o.material.color, o.material.emission));
        }
    }

    /// Lo que se hace después de oír a todos.
    fn settle(&mut self, coded: &mut Coded, mut after: After, seconds: f32) {
        // Lo que cuelga de lo copiado se copia también.
        for (of, id) in std::mem::take(&mut after.families) {
            self.copy_parts(coded, of, id, &mut after);
            after.moved = true;
        }
        if !after.removed.is_empty() {
            let mut all = self.base.descendants(&after.removed);
            all.extend(&after.removed);
            for scene in [&mut self.base, &mut self.posed, &mut self.now] {
                scene.objects.retain(|o| !all.contains(&o.id));
            }
            if let Some(simulation) = &mut self.simulation {
                simulation.leave(&all);
            }
            self.roles.retain(|r| !all.contains(&r.0));
            self.first.retain(|id, _| !all.contains(id));
            coded.ids.retain(|id, _| !all.contains(id));
            coded.minds.retain(|m| !all.contains(&m.0));
            coded.starts.retain(|id, _| !all.contains(id));
            coded.placed.retain(|id, _| !all.contains(id));
            coded.sent.retain(|id, _| !all.contains(id));
            coded.fresh.retain(|n| !all.contains(&ObjectId(n.id)));
        }
        if after.moved {
            self.seat_placed(coded);
        }
        for (id, by) in std::mem::take(&mut after.born) {
            let Some(o) = self.now.share(id) else { continue };
            if coded.starts.contains_key(&id) {
                coded.starts.insert(id, o.transform);
            }
            if o.physics.kind == PhysicsKind::None {
                continue;
            }
            let Some(simulation) = &mut self.simulation else { continue };
            if simulation.join(&o) && simulation.leads(id) {
                coded.placed.remove(&id);
                simulation.kick(id, by);
                if let Some(o) = self.posed.get_mut(id) {
                    o.transform = self.now.get(id).map_or(o.transform, |n| n.transform);
                }
            }
        }
        // Mover algo con física es darle velocidad: así empuja a los demás y choca con ellos.
        for (id, by) in after.led {
            let Some(from) = self.now.get(id).map(|o| o.transform) else { continue };
            let Some(simulation) = &mut self.simulation else { continue };
            let rate = by.map(|v| (v != 0.0).then(|| v / seconds.max(1e-3)));
            let [x, y, z, a, b, c] = rate;
            let pace = vec3(x.unwrap_or(0.0), y.unwrap_or(0.0), z.unwrap_or(0.0)).length();
            if pace > RUSH {
                let to = Transform { position: from.position + vec3(by[0], by[1], by[2]), rotation: from.rotation + vec3(by[3], by[4], by[5]), ..from };
                simulation.seat(id, &to);
                for scene in [&mut self.posed, &mut self.now] {
                    if let Some(o) = scene.get_mut(id) {
                        o.transform = to;
                    }
                }
            } else {
                simulation.drive(id, [x, y, z], [a, b, c]);
            }
            // Puede que no llegue a donde creen: se les vuelve a contar.
            if let Some(sent) = coded.sent.get_mut(&id) {
                sent.id = u32::MAX;
            }
        }
    }

    /// Cambia algo en todas las versiones de la escena.
    fn in_all(&mut self, id: ObjectId, change: impl Fn(&mut edilpir_scene::Object)) {
        for scene in [&mut self.base, &mut self.posed, &mut self.now] {
            if let Some(o) = scene.get_mut(id) {
                change(o);
            }
        }
    }

    fn place(&mut self, coded: &mut Coded, id: ObjectId, to: Transform, after: &mut After) {
        if id == self.player() {
            let turned = Affine::rotation(vec3(0.0, self.facing, 0.0));
            let offset = self.hero.as_ref().map_or(Vec3::Y * (self.walker.height * 0.5), |h| turned.vector(h.offset));
            let feet = to.position - offset;
            // Cambiarle el giro o el tamaño no lo mueve.
            if (feet - Vec3::from_array(self.walker.feet)).length() > 1e-4 {
                self.walker.feet = feet.to_array();
                self.eyes = feet.y;
            }
            return;
        }
        let Some(from) = self.now.get(id).map(|o| o.transform) else { return };
        // A un cuerpo que se cae lo lleva la física: se cambia de sitio en ella.
        if let Some(simulation) = self.simulation.as_mut().filter(|s| s.leads(id)) {
            let to = Transform { scale: from.scale, ..to };
            if to != from {
                simulation.seat(id, &to);
            }
            for scene in [&mut self.posed, &mut self.now] {
                if let Some(o) = scene.get_mut(id) {
                    o.transform = to;
                }
            }
            return;
        }
        after.moved = true;
        coded.placed.insert(id, to);
        if let Some(o) = self.now.get_mut(id) {
            o.transform = to;
        }
    }

    /// Añade una copia de un objeto y nada más.
    fn copy(&mut self, coded: &mut Coded, of: ObjectId, after: &mut After) -> Option<ObjectId> {
        if self.base.objects.len() >= CROWD {
            return None;
        }
        let place = self.now.get(of)?.transform;
        let mut new = None;
        for scene in [&mut self.base, &mut self.posed, &mut self.now] {
            let name = scene.get(of)?.name.clone();
            new = scene.duplicate(of);
            scene.get_mut(new?)?.name = name;
        }
        let id = new?;
        coded.placed.insert(id, place);
        after.born.push((id, Vec3::ZERO));
        if let Some(role) = self.roles.iter().find(|r| r.0 == of).copied() {
            self.board.total += (role.1.kind == RoleKind::Treasure) as u32;
            self.roles.push((id, role.1, role.2));
        }
        if self.airy.contains(&of) {
            self.airy.insert(id);
        }
        if let Some(first) = self.first.get(&of).copied() {
            self.first.insert(id, first);
        }
        if let Some(mind) = self.base.get(of).and_then(|o| Behavior::new(o.acts())) {
            coded.minds.push((id, true, mind));
            // Mide lo que medía el original, aunque ahora lata.
            let scale = coded.starts.get(&of).map_or(place.scale, |s| s.scale);
            coded.starts.insert(id, Transform { scale, ..place });
        }
        if coded.running.is_some() {
            let script = coded.ids.get(&of).copied();
            coded.ids.extend(script.map(|s| (id, s)));
            coded.sent.insert(id, Seen { id: u32::MAX, ..Seen::default() });
            let name = self.base.get(id).map_or(String::new(), |o| o.name.to_string());
            coded.fresh.push(Named { id: id.0, script, name });
        }
        new
    }

    fn copy_parts(&mut self, coded: &mut Coded, of: ObjectId, id: ObjectId, after: &mut After) {
        let children: Vec<ObjectId> = self.base.objects.iter().filter(|o| o.parent() == Some(of)).map(|o| o.id).collect();
        for child in children {
            let Some(new) = self.copy(coded, child, after) else { continue };
            coded.placed.remove(&new);
            for scene in [&mut self.base, &mut self.posed, &mut self.now] {
                scene.rehang(new, id);
            }
            self.copy_parts(coded, child, new, after);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::cube;
    use edilpir_scene::{Physics, Tongue};

    fn none() -> Modifiers {
        Modifiers::default()
    }

    fn script(o: &mut edilpir_scene::Object, body: &str) {
        o.set_script(Some((Tongue::C, &format!("#include \"edilpir.h\"\n{body}"))));
    }

    /// Un suelo, un personaje de pie y lo que se añada.
    fn stage(more: impl FnOnce(&mut Scene)) -> (Editor, ObjectId) {
        let mut scene = crate::new_scene();
        scene.add("Suelo", Arc::new(edilpir_geometry::plane(20.0)), false).physics = Physics::new(PhysicsKind::Wall);
        let hero = scene.add("Héroe", Arc::new(cube(1.0)), false);
        (hero.transform.position, hero.transform.scale) = (vec3(0.0, 0.8, 0.0), vec3(0.6, 1.6, 0.6));
        let hero = hero.id;
        more(&mut scene);
        let mut e = Editor::new(scene);
        e.document.select(Some(hero));
        (e, hero)
    }

    /// Dibuja hasta que empiece la partida, o hasta que se diga por qué no.
    fn wait(e: &mut Editor) {
        for _ in 0..2000 {
            e.poll_code();
            if e.game.is_some() || !e.code.is_building() {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        panic!("no acaba de compilar");
    }

    fn begin(e: &mut Editor) {
        assert_eq!(e.event(Event::Key(Key::F5, none())), Some(Request::RunScripts), "no ha preguntado");
        assert!(e.game.is_none());
        e.allow_scripts(true);
        wait(e);
        assert!(e.game.is_some(), "{}", e.message);
    }

    /// Pasan segundos de juego. Devuelve si sigue.
    fn run(e: &mut Editor, seconds: f32) -> bool {
        let mut game = e.game.take().unwrap();
        for _ in 0..(seconds * 60.0) as u32 {
            game.advance(1.0 / 60.0);
        }
        e.game = Some(game);
        e.game.as_ref().unwrap().fault.is_none()
    }

    fn ready() -> bool {
        crate::script::is_ready()
    }

    #[test]
    fn scripts_move_copy_push_and_talk() {
        if !ready() {
            return;
        }
        let mut ids = [ObjectId(0); 3];
        let (mut e, hero) = stage(|scene| {
            let lift = scene.add("Montacargas", Arc::new(cube(1.0)), false);
            (lift.transform.position, lift.transform.scale) = (vec3(4.0, 0.1, 0.0), vec3(2.0, 0.2, 2.0));
            script(lift, "void al_actualizar(Objeto yo, float s) { if (tiempo() > 0.5f) mover(yo, 0, s, 0); }");
            ids[0] = lift.id;
            let maker = scene.add("Molde", Arc::new(cube(0.3)), false);
            maker.transform.position = vec3(-5.0, 3.0, 0.0);
            let id = maker.id;
            script(
                maker,
                "void al_actualizar(Objeto yo, float s) {\n if (memoria(yo)[0] == 0 && tecla_pulsada('E')) {\n  Objeto otro = copiar(yo); memoria(otro)[0] = 1; poner(otro, -5, 5, 0); colorear(otro, 1, 0, 0);\n  mensaje(\"van %g\", puntos_total() + 1); puntos(1); escribir(\"copia %u\", otro);\n }\n if (memoria(yo)[0] == 1) { memoria(yo)[1] += s; if (memoria(yo)[1] > 0.5f) borrar(yo); }\n}",
            );
            ids[1] = id;
            let part = scene.add("Adorno", Arc::new(cube(0.1)), false);
            part.transform.position = vec3(-5.0, 3.5, 0.0);
            let part = part.id;
            scene.set_parent(part, Some(id));
            let ball = scene.add("Bola", Arc::new(cube(0.4)), false);
            ball.transform.position = vec3(0.0, 0.21, 6.0);
            ball.physics = Physics::new(PhysicsKind::Solid);
            script(ball, "void al_actualizar(Objeto yo, float s) { if (tecla_pulsada('Q')) empujar(yo, 0, 6, 0); if (tecla_pulsada('T')) poner(yo, 7, 2, 7); }");
            ids[2] = ball.id;
        });
        let before = e.document.scene.clone();
        begin(&mut e);
        let at = |e: &Editor, id| e.game.as_ref().unwrap().now.get(id).unwrap().transform.position;
        // De pie en él, sube con él.
        e.game.as_mut().unwrap().walker.feet = [4.0, 0.21, 0.0];
        assert!(run(&mut e, 1.5));
        assert!((at(&e, ids[0]).y - 1.1).abs() < 0.05 && (at(&e, hero).y - 2.0).abs() < 0.08, "{:?} {:?}", at(&e, ids[0]), at(&e, hero));
        let count = |e: &Editor| e.game.as_ref().unwrap().now.objects.len();
        let first = count(&e);
        e.event(Event::Key(Key::Char('E'), none()));
        e.event(Event::KeyUp(Key::Char('E')));
        run(&mut e, 0.1);
        let game = e.game.as_ref().unwrap();
        assert_eq!((count(&e), game.board.points, game.coded.as_ref().unwrap().said().0), (first + 2, 1.0, "van 1"));
        let new = &game.now.objects[first];
        assert!(new.transform.position.y == 5.0 && new.material.color == [1.0, 0.0, 0.0] && game.now.get(ids[1]).unwrap().material.color != new.material.color);
        // Lo que cuelga del molde cuelga también de la copia, y donde toca.
        assert!((game.now.objects[first + 1].transform.position - vec3(-5.0, 5.5, 0.0)).length() < 1e-4);
        run(&mut e, 0.6);
        assert_eq!(count(&e), first);
        // Un empujón y un viaje, y la física sigue desde ahí.
        e.event(Event::Key(Key::Char('Q'), none()));
        run(&mut e, 0.4);
        assert!(at(&e, ids[2]).y > 1.2, "{:?}", at(&e, ids[2]));
        e.event(Event::Key(Key::Char('T'), none()));
        run(&mut e, 0.1);
        assert!(at(&e, ids[2]).x > 6.9 && at(&e, ids[2]).y < 2.1);
        run(&mut e, 1.5);
        assert!((at(&e, ids[2]) - vec3(7.0, 0.2, 7.0)).length() < 0.1, "{:?}", at(&e, ids[2]));
        // Otra vez, sin compilar ni preguntar, y al salir todo está como estaba.
        assert_eq!(e.event(Event::Key(Key::Char('R'), none())), None);
        assert!(e.game.as_ref().unwrap().coded.is_some());
        run(&mut e, 0.1);
        e.event(Event::Key(Key::Escape, none()));
        assert!(e.document.scene == before && !e.document.undo());
    }

    #[test]
    fn moved_bodies_push_and_copies_fall_with_their_children() {
        if !ready() {
            return;
        }
        let mut ids = [ObjectId(0); 4];
        let solid = |o: &mut edilpir_scene::Object, at: Vec3| {
            o.transform.position = at;
            o.physics = Physics::new(PhysicsKind::Solid);
        };
        let (mut e, _) = stage(|scene| {
            // Uno va a 2 m/s contra otro, que nadie mueve.
            let ram = scene.add("Ariete", Arc::new(cube(0.5)), false);
            solid(ram, vec3(-6.0, 0.26, 6.0));
            script(ram, "void al_actualizar(Objeto yo, float s) { mover(yo, 2 * s, 0, 0); }");
            ids[0] = ram.id;
            let still = scene.add("Quieto", Arc::new(cube(0.5)), false);
            solid(still, vec3(-4.5, 0.26, 6.0));
            ids[1] = still.id;
            // Este hace copias que caen una encima de otra, con algo que gira colgando.
            let mold = scene.add("Molde", Arc::new(cube(0.5)), false);
            solid(mold, vec3(5.0, 0.26, -5.0));
            script(mold, "void al_actualizar(Objeto yo, float s) { if (memoria(yo)[0] == 0 && tecla_pulsada('E')) { Objeto o = copiar(yo); memoria(o)[0] = 1; poner(o, 5, 1.5f, -5); empujar(o, 0, 1, 0); } if (tecla_pulsada('Q') && memoria(yo)[0] == 1) borrar(yo); }");
            ids[2] = mold.id;
            let part = scene.add("Aspa", Arc::new(cube(0.1)), false);
            part.transform.position = vec3(5.0, 0.8, -5.0);
            script(part, "void al_actualizar(Objeto yo, float s) { if (tiempo() > 1) puntos(s); }");
            ids[3] = part.id;
            let (part, mold) = (ids[3], ids[2]);
            scene.set_parent(part, Some(mold));
        });
        begin(&mut e);
        let at = |e: &Editor, id| e.game.as_ref().unwrap().now.get(id).unwrap().transform.position;
        run(&mut e, 2.0);
        // Ni lo atraviesa ni se monta encima: lo empuja.
        let (ram, still) = (at(&e, ids[0]), at(&e, ids[1]));
        assert!(ram.x > -3.5 && still.x - ram.x > 0.49 && ram.y < 0.35 && still.y < 0.35, "{ram:?} {still:?}");
        for _ in 0..2 {
            e.event(Event::Key(Key::Char('E'), none()));
            e.event(Event::KeyUp(Key::Char('E')));
            run(&mut e, 1.2);
        }
        let game = e.game.as_ref().unwrap();
        let mut heights: Vec<f32> = game.now.objects.iter().filter(|o| &*o.name == "Molde").map(|o| o.transform.position.y).collect();
        heights.sort_by(f32::total_cmp);
        assert!(heights.len() == 3 && (heights[1] - 0.76).abs() < 0.05 && (heights[2] - 1.27).abs() < 0.08, "{heights:?}");
        // Las aspas de las copias también suman: 3,4 segundos de la primera, y 2,4 y 1,2.
        assert!((game.board.points - 7.0).abs() < 0.3, "{}", game.board.points);
        // Al borrarlas dejan de estorbar.
        e.event(Event::Key(Key::Char('Q'), none()));
        run(&mut e, 0.5);
        let game = e.game.as_ref().unwrap();
        assert!(game.fault.is_none() && game.now.objects.iter().filter(|o| &*o.name == "Molde").count() == 1);
    }

    #[test]
    fn nodes_play_without_a_compiler() {
        let recipe = |e: &mut Editor, id: ObjectId, all: &[(u32, u32, [u32; 2], &[f32])]| {
            let nodes: Vec<edilpir_scene::Node> = all
                .iter()
                .map(|&(op, mode, [a, b], own)| {
                    let mut values = [0.0; 12];
                    values[..own.len()].copy_from_slice(own);
                    edilpir_scene::Node { op, mode, links: [a, b, NONE, NONE, NONE, NONE], values, at: [0.0; 2] }
                })
                .collect();
            e.document.scene.get_mut(id).unwrap().set_acts(&nodes).unwrap();
        };
        const NONE: u32 = u32::MAX;
        let mut ids = [ObjectId(0); 3];
        let (mut e, _) = stage(|scene| {
            for (i, at) in [vec3(3.0, 0.5, 0.0), vec3(-5.0, 0.5, 0.0), vec3(0.0, 0.3, 8.0)].into_iter().enumerate() {
                let o = scene.add(["Lámpara", "Molde", "Caja"][i], Arc::new(cube(0.5)), false);
                (o.transform.position, ids[i]) = (at, o.id);
            }
            scene.get_mut(ids[2]).unwrap().physics = Physics::new(PhysicsKind::Solid);
        });
        // Cerca se enciende, y al irse se apaga.
        recipe(&mut e, ids[0], &[(4, 0, [NONE; 2], &[2.0]), (20, 0, [0, NONE], &[1.0, 0.0, 0.0, 5.0])]);
        // Con la E sale una copia que avanza y a los 0,5 segundos se borra; el molde no se ve.
        recipe(
            &mut e,
            ids[1],
            &[
                (2, 1, [NONE; 2], &[]),
                (23, 1, [0, NONE], &[]),
                (1, 2, [NONE; 2], &[]),
                (21, 0, [2, NONE], &[]),
                (1, 1, [NONE; 2], &[]),
                (15, 1, [4, NONE], &[0.0, 0.0, 6.0]),
                (6, 0, [4, NONE], &[0.5]),
                (21, 2, [6, NONE], &[]),
                (24, 0, [7, NONE], &[2.0]),
            ],
        );
        recipe(&mut e, ids[2], &[(2, 3, [NONE; 2], &[]), (22, 0, [0, NONE], &[0.0, 6.0, 0.0])]);
        let before = e.document.scene.clone();
        assert_eq!(e.event(Event::Key(Key::F5, none())), None, "no ejecuta código: no hay nada que preguntar");
        fn game(e: &Editor) -> &Game {
            e.game.as_ref().unwrap()
        }
        let glow = |e: &Editor| game(e).now.get(ids[0]).unwrap().material.emission;
        run(&mut e, 0.2);
        assert!(glow(&e) == 0.0 && game(&e).now.get(ids[1]).unwrap().hidden);
        e.game.as_mut().unwrap().walker.feet = [3.0, 0.0, 1.5];
        run(&mut e, 0.1);
        assert!(glow(&e) == 5.0);
        e.game.as_mut().unwrap().walker.feet = [0.0, 0.0, 0.0];
        run(&mut e, 0.1);
        assert!(glow(&e) == 0.0);
        let first = game(&e).now.objects.len();
        for key in ['E', 'Q'] {
            e.event(Event::Key(Key::Char(key), none()));
            e.event(Event::KeyUp(Key::Char(key)));
        }
        run(&mut e, 0.3);
        let all = &game(&e).now.objects;
        let bullet = all.last().unwrap();
        assert!(all.len() == first + 1 && !bullet.hidden && (bullet.transform.position.z - 1.7).abs() < 0.3, "{:?}", bullet.transform);
        assert!(game(&e).now.get(ids[2]).unwrap().transform.position.y > 1.2);
        run(&mut e, 0.4);
        assert!(game(&e).now.objects.len() == first && game(&e).board.points == 2.0);
        // Otra vez, y fuera: el documento no ha cambiado.
        e.event(Event::Key(Key::Char('R'), none()));
        assert!(game(&e).coded.is_some());
        run(&mut e, 0.1);
        e.event(Event::Key(Key::Escape, none()));
        assert!(e.document.scene == before);
        // Y se guarda con el proyecto.
        let back = edilpir_scene::from_bytes(&edilpir_scene::to_bytes(&before)).unwrap();
        assert!(back.get(ids[1]).unwrap().acts() == before.get(ids[1]).unwrap().acts() && edilpir_scene::to_bytes(&back) == edilpir_scene::to_bytes(&before));
    }

    #[test]
    fn enemies_see_chase_and_catch() {
        if !ready() {
            return;
        }
        let chase = crate::script::EXAMPLES[2].1[0].1;
        let mut ids = [ObjectId(0); 2];
        let (mut e, _) = stage(|scene| {
            for (i, z) in [-4.0, 4.0].into_iter().enumerate() {
                let o = scene.add("Enemigo", Arc::new(cube(0.8)), false);
                (o.transform.position, ids[i]) = (vec3(0.0, 0.4, z), o.id);
                o.set_script(Some((Tongue::C, chase)));
            }
            // El segundo está detrás de un muro.
            let wall = scene.add("Muro", Arc::new(cube(1.0)), false);
            (wall.transform.position, wall.transform.scale) = (vec3(0.0, 1.0, 2.0), vec3(6.0, 2.0, 0.2));
        });
        begin(&mut e);
        run(&mut e, 0.9);
        let z = |e: &Editor, i: usize| e.game.as_ref().unwrap().now.get(ids[i]).unwrap().transform.position.z;
        assert!((z(&e, 0) + 2.2).abs() < 0.15 && z(&e, 1) == 4.0, "{} {}", z(&e, 0), z(&e, 1));
        run(&mut e, 1.5);
        assert!(e.game.as_ref().unwrap().board.falls >= 1);
        // Sin personaje también hay a quien perseguir.
        e.event(Event::Key(Key::Escape, none()));
        e.document.select(None);
        e.event(Event::Key(Key::F5, none()));
        wait(&mut e);
        let game = e.game.as_mut().unwrap();
        assert!(game.hero.is_none());
        game.walker.feet = [5.0, 0.0, -4.0];
        run(&mut e, 0.5);
        let x = e.game.as_ref().unwrap().now.get(ids[0]).unwrap().transform.position.x;
        assert!((x - 1.0).abs() < 0.1, "{x}");
    }

    #[test]
    fn a_fault_comes_back_to_its_line_and_no_means_no() {
        if !ready() {
            return;
        }
        let mut id = ObjectId(0);
        let (mut e, _) = stage(|scene| {
            let o = scene.add("Trampa", Arc::new(cube(0.8)), false);
            o.transform.position = vec3(5.0, 0.4, 0.0);
            script(o, "int nada;\nvoid al_actualizar(Objeto yo, float s) {\n    if (tiempo() > 0.3f) puntos(1 / nada);\n}");
            id = o.id;
        });
        assert_eq!(e.event(Event::Key(Key::F5, none())), Some(Request::RunScripts));
        e.allow_scripts(false);
        assert!(e.game.as_ref().unwrap().coded.is_none());
        e.event(Event::Key(Key::Escape, none()));
        e.code.refused = false;
        begin(&mut e);
        assert!(!run(&mut e, 0.6));
        // Al dibujar se vuelve al editor, con el código abierto donde ha fallado.
        let mut frames = 0;
        while e.game.is_some() {
            e.draw(900, 700, 1.0);
            frames += 1;
            assert!(frames < 5);
        }
        assert!(e.code.open && e.document.selection() == Some(id) && e.message.contains("línea 4") && e.message.contains("cero"), "{}", e.message);
        e.draw(900, 700, 1.0);
        assert!(!e.document.has_unsaved_changes());
        // Se corrige escribiendo, lo tienen también los demás iguales, y se deshace de una vez.
        let twin = e.document.scene.duplicate(id).unwrap();
        e.event(Event::Key(Key::Char('A'), Modifiers { ctrl: true, shift: false }));
        "// nada".chars().for_each(|c| _ = e.event(Event::Text(c)));
        e.event(Event::Key(Key::Escape, none()));
        let text = |e: &Editor, id| e.document.scene.get(id).unwrap().script().unwrap().1.to_owned();
        assert!(text(&e, id) == "// nada" && text(&e, twin) == "// nada" && e.document.has_unsaved_changes());
        // Lo escrito aquí se ejecuta sin preguntar.
        assert_eq!(e.event(Event::Key(Key::F5, none())), None);
        wait(&mut e);
        assert!(run(&mut e, 0.6));
        e.event(Event::Key(Key::Escape, none()));
        e.document.undo();
        assert!(text(&e, id).contains("1 / nada"));
        e.draw(900, 700, 1.0);
        assert!(e.code.open);
    }

    #[test]
    fn an_exported_game_takes_its_scripts_without_the_text() {
        if !ready() {
            return;
        }
        let folder = std::env::temp_dir().join(format!("edilpir-exporta-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let path = folder.join("juego.exe");
        let mut id = ObjectId(0);
        let (mut e, _) = stage(|scene| {
            let o = scene.add("Rueda", Arc::new(cube(0.8)), false);
            o.transform.position = vec3(5.0, 0.4, 0.0);
            script(o, "// un secreto\nvoid al_actualizar(Objeto yo, float s) { girar(yo, 0, 90 * s, 0); }");
            id = o.id;
        });
        e.export_game(&path);
        assert!(e.message.starts_with("Juego guardado"), "{}", e.message);
        let package = crate::package::read(&path).unwrap().unwrap();
        std::fs::remove_dir_all(&folder).unwrap();
        assert!(!package.program.is_empty() && package.scene.get(id).unwrap().script().unwrap().1 == "0");
        assert!(!edilpir_scene::to_bytes(&package.scene).windows(7).any(|w| w == b"secreto"));
        let mut e = Editor::playing(package);
        assert!(run(&mut e, 0.5));
        let turn = e.game.as_ref().unwrap().now.get(id).unwrap().transform.rotation.y;
        assert!((turn - 45f32.to_radians()).abs() < 0.03, "{turn}");
        e.draw(400, 300, 1.0);
    }
}
