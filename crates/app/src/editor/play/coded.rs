//! Los scripts durante una partida: qué se les cuenta en cada imagen y qué pasa con lo que
//! piden.

use super::*;
use crate::script::{Ask, Host, Moment, Named, Seen, collect};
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

/// El programa de los scripts y lo que hay que recordar de lo que ha pedido.
pub(super) struct Coded {
    host: Host,
    program: PathBuf,
    sources: Vec<Source>,
    /// Los que tienen script.
    ids: HashSet<ObjectId>,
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

fn pose(t: &Transform) -> [f32; 9] {
    let [a, b, c] = [t.position, t.rotation, t.scale].map(Vec3::to_array);
    [a[0], a[1], a[2], b[0], b[1], b[2], c[0], c[1], c[2]]
}

fn transform([a, b, c, d, e, f, g, h, i]: [f32; 9]) -> Transform {
    Transform { position: vec3(a, b, c), rotation: vec3(d, e, f), scale: vec3(g, h, i) }
}

impl Coded {
    /// Con lo que se ha puesto en marcha, para repetirlo.
    pub fn program(self) -> (PathBuf, Vec<Source>) {
        (self.program, self.sources)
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
    /// Pone en marcha los scripts de la escena.
    pub(super) fn begin_scripts(&mut self, program: &Path, sources: Vec<Source>) -> Result<(), String> {
        let which = collect(&self.base).1;
        let mut named: Vec<Named> = self.base.objects.iter().zip(&which).map(|(o, &script)| Named { id: o.id.0, script, name: o.name.to_string() }).collect();
        let ids = self.base.objects.iter().zip(&which).filter(|(_, w)| w.is_some()).map(|(o, _)| o.id).collect();
        if self.hero.is_none() {
            named.push(Named { id: self.pusher.0, script: None, name: "Jugador".into() });
        }
        let sent = named.iter().map(|n| (ObjectId(n.id), Seen { id: u32::MAX, ..Seen::default() })).collect();
        let host = Host::start(program, &named)?;
        self.coded = Some(Box::new(Coded {
            host,
            program: program.to_path_buf(),
            sources,
            ids,
            placed: HashMap::new(),
            sent,
            touching: HashSet::new(),
            tapped: Vec::new(),
            button: false,
            turned: [0.0; 2],
            said: (String::new(), 0.0),
            notes: Vec::new(),
        }));
        Ok(())
    }

    /// Lo que han escrito los scripts, que se lee al volver.
    pub(super) fn last_notes(&mut self) -> Vec<String> {
        self.coded.as_mut().map_or_else(|| std::mem::take(&mut self.notes), |c| std::mem::take(&mut c.notes))
    }

    /// Pone lo que han movido donde lo dejaron.
    pub(super) fn set_placed(&mut self) {
        let Some(coded) = &self.coded else { return };
        for (id, place) in &coded.placed {
            if let Some(o) = self.now.get_mut(*id) {
                o.transform = *place;
            }
        }
        if !coded.placed.is_empty() {
            self.now.follow();
            // Los hijos que ellos mismos han movido no siguen a su padre.
            for (id, place) in &coded.placed {
                if let Some(o) = self.now.get_mut(*id).filter(|o| o.parent().is_some()) {
                    o.transform = *place;
                }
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

    /// Les toca a los scripts, y se hace lo que pidan.
    pub(super) fn run_scripts(&mut self, seconds: f32) -> Result<(), Fault> {
        let Some(mut coded) = self.coded.take() else { return Ok(()) };
        coded.said.1 = (coded.said.1 - seconds).max(0.0);
        let reach = self.walker.height * 0.03;
        let mut touching = HashSet::new();
        for &id in &coded.ids {
            if Some(id) != self.hero.as_ref().map(|h| h.id)
                && self.now.get(id).is_some_and(|o| !o.hidden)
                && self.walker.touches(&only(&self.now, &self.with_parts(id)), reach)
            {
                touching.insert(id);
            }
        }
        let mut touched: Vec<u32> = touching.difference(&coded.touching).map(|id| id.0).collect();
        touched.sort_unstable();
        coded.touching = touching;
        let mut keys: Vec<u32> = self.held.iter().filter_map(|k| code(*k)).chain(coded.button.then_some(BUTTON)).collect();
        keys.append(&mut coded.tapped);
        let moment = Moment {
            seconds,
            time: self.time,
            next: self.base.next_id().0,
            player: self.player().0,
            grounded: self.walker.grounded,
            turned: std::mem::take(&mut coded.turned),
            points: self.board.points,
            keys,
            seen: self.news(&mut coded),
            touched,
        };
        let asked = {
            let (now, ground, own) = (&self.now, &self.ground, self.own());
            let sources = std::mem::take(&mut coded.sources);
            let scripted = now.objects.iter().filter(|o| coded.ids.contains(&o.id));
            let boxes: Vec<(ObjectId, Vec3, Vec3)> = scripted.filter_map(|o| Scene::bounds([o]).map(|(low, high)| (o.id, low, high))).collect();
            let look = |from: [f32; 3], to: [f32; 3]| {
                // Ni quien juega ni los que están en los extremos se tapan a sí mismos.
                let mut skip = own.clone();
                let within = |p: [f32; 3], low: Vec3, high: Vec3| (0..3).all(|k| p[k] >= low.to_array()[k] && p[k] <= high.to_array()[k]);
                skip.extend(boxes.iter().filter(|(_, low, high)| within(from, *low, *high) || within(to, *low, *high)).map(|b| b.0));
                clear(from, to, &obstacles(now, ground, &skip)) > 0.97
            };
            let asked = coded.host.step(&moment, look, &sources);
            coded.sources = sources;
            coded.notes.extend(coded.host.notes());
            asked
        };
        let asked = match asked {
            Ok(asked) => asked,
            Err(fault) => {
                self.notes = std::mem::take(&mut coded.notes);
                return Err(fault);
            }
        };
        let mut families = Vec::new();
        let (mut removed, mut moved) = (HashSet::new(), false);
        for ask in asked {
            match ask {
                Ask::Place(id, to) => {
                    self.place(&mut coded, ObjectId(id), transform(to));
                    moved = true;
                }
                Ask::Show(id, on) => self.in_all(ObjectId(id), |o| o.hidden = !on),
                Ask::Paint(id, color) => self.in_all(ObjectId(id), |o| o.material.color = color),
                Ask::Glow(id, by) => self.in_all(ObjectId(id), |o| o.material.emission = by),
                Ask::Copy(of, id) => {
                    let (of, id) = (ObjectId(of), ObjectId(id));
                    if self.copy(&mut coded, of) == Some(id) {
                        coded.ids.insert(id);
                        coded.sent.insert(id, Seen { id: u32::MAX, ..Seen::default() });
                        families.push((of, id));
                    }
                }
                Ask::Remove(id) => _ = removed.insert(ObjectId(id)),
                Ask::Jump(height) => {
                    self.walker.velocity[1] = (2.0 * self.base.world.gravity.max(0.0) * height).sqrt();
                    (self.walker.grounded, self.walker.air) = (false, 1.0);
                }
                Ask::Push(id, by) => {
                    let (id, by) = (ObjectId(id), Vec3::from_array(by));
                    if id == self.player() {
                        self.walker.velocity = (Vec3::from_array(self.walker.velocity) + by).to_array();
                        self.walker.grounded &= by.y <= 0.0;
                    } else if let Some(simulation) = &mut self.simulation {
                        simulation.kick(id, by, None);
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
        // Lo que cuelga de lo copiado se copia también, pero los scripts no lo ven.
        for (of, id) in families {
            self.copy_parts(&mut coded, of, id);
            moved = true;
        }
        if !removed.is_empty() {
            let mut all = self.base.descendants(&removed);
            all.extend(removed);
            for scene in [&mut self.base, &mut self.posed, &mut self.now] {
                scene.objects.retain(|o| !all.contains(&o.id));
            }
            self.roles.retain(|r| !all.contains(&r.0));
            coded.ids.retain(|id| !all.contains(id));
            coded.placed.retain(|id, _| !all.contains(id));
            coded.sent.retain(|id, _| !all.contains(id));
        }
        self.coded = Some(coded);
        if moved {
            self.now.follow();
            self.set_placed();
        }
        Ok(())
    }

    /// Cambia algo en todas las versiones de la escena.
    fn in_all(&mut self, id: ObjectId, change: impl Fn(&mut edilpir_scene::Object)) {
        for scene in [&mut self.base, &mut self.posed, &mut self.now] {
            if let Some(o) = scene.get_mut(id) {
                change(o);
            }
        }
    }

    fn place(&mut self, coded: &mut Coded, id: ObjectId, to: Transform) {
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
        if self.simulation.as_mut().is_some_and(|s| s.kick(id, Vec3::ZERO, (from.position != to.position).then(|| to.position - from.position))) {
            for scene in [&mut self.posed, &mut self.now] {
                if let Some(o) = scene.get_mut(id) {
                    o.transform.position = to.position;
                }
            }
            return;
        }
        coded.placed.insert(id, to);
        if let Some(o) = self.now.get_mut(id) {
            o.transform = to;
        }
    }

    /// Añade una copia de un objeto y nada más.
    fn copy(&mut self, coded: &mut Coded, of: ObjectId) -> Option<ObjectId> {
        let place = self.now.get(of)?.transform;
        let mut new = None;
        for scene in [&mut self.base, &mut self.posed, &mut self.now] {
            let name = scene.get(of)?.name.clone();
            new = scene.duplicate(of);
            scene.get_mut(new?)?.name = name;
        }
        let id = new?;
        coded.placed.insert(id, place);
        if let Some(role) = self.roles.iter().find(|r| r.0 == of).copied() {
            self.board.total += (role.1.kind == RoleKind::Treasure) as u32;
            self.roles.push((id, role.1, role.2));
        }
        if self.airy.contains(&of) {
            self.airy.insert(id);
        }
        new
    }

    fn copy_parts(&mut self, coded: &mut Coded, of: ObjectId, id: ObjectId) {
        let children: Vec<ObjectId> = self.base.objects.iter().filter(|o| o.parent() == Some(of)).map(|o| o.id).collect();
        // Con lo que mide una copia de una familia entera no se llega lejos sin querer.
        if self.base.objects.len() + children.len() > 20_000 {
            return;
        }
        for child in children {
            let Some(new) = self.copy(coded, child) else { continue };
            coded.placed.remove(&new);
            for scene in [&mut self.base, &mut self.posed, &mut self.now] {
                scene.rehang(new, id);
            }
            self.copy_parts(coded, child, new);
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
