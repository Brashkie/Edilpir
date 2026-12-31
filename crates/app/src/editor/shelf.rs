//! La biblioteca de materiales y las bolas con las que se enseñan.
//!
//! El panel es del núcleo (`crates/kernels/native/shelf.zig`), y también los materiales que
//! vienen hechos (`library.zig`). Aquí se dibujan las bolas y se ponen los materiales.

use super::panels::{Act, NONE, SHAPES, Shell, Text};
use super::{Editor, Request};
use crate::instances;
use edilpir_geometry::{plane, sphere};
use edilpir_kernels::tasks::Pool;
use edilpir_kernels::render::blend;
use edilpir_kernels::shader::{MOST, Node};
use edilpir_math::{Vec3, vec3};
use edilpir_raster::{Camera, Image, Options, Renderer, Shine, Style};
use edilpir_scene::{Maps, Material, Object, ObjectId, Pattern, Scene, Shared, Texture};
use edilpir_ui::{Rect, Ui};
use std::collections::HashSet;
use std::ffi::c_void;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

/// Grupo de los materiales de la escena; los demás son los del núcleo, contando desde 1.
const OF_SCENE: u32 = 6;
/// Las formas que se pueden añadir.
const FORMS: u32 = 7;
/// Los que ha guardado cada uno.
const MINE: u32 = 8;
/// Bolas de la escena que se enseñan, y las que se guardan dibujadas.
const MOST_OF_SCENE: usize = 64;
const MOST_KEPT: usize = 160;
/// Lo que se puede tardar en dibujar bolas en cada fotograma.
const BUDGET: Duration = Duration::from_millis(12);
/// Veces que se dibuja cada una, para que no tenga dientes de sierra.
const PASSES: u32 = 8;

#[repr(C)]
struct State {
    group: u32,
    offset: f32,
    wheel: f32,
    held: u32,
    from: [i32; 2],
    dragged: bool,
}

#[repr(C)]
struct Card {
    name: Text,
    pixels: *const u32,
}

#[allow(improper_ctypes)] // las estructuras son del núcleo
unsafe extern "C" {
    fn edilpir_ball_side(text: i32) -> i32;
    fn edilpir_shelf_height(text: i32, gap: i32) -> i32;
    fn edilpir_shelf(ui: *mut c_void, r: *const Rect, gap: i32, shell: *mut Shell, state: *mut State, cards: *const Card, count: usize, act: *mut Act) -> u32;
    fn edilpir_shelf_ghost(ui: *mut c_void, pixels: *const u32, side: i32);
    fn edilpir_library(which: usize, name: *mut Text, group: *mut u32, material: *mut Material, nodes: *mut [Node; MOST]) -> u32;
}

/// Todo lo que decide de qué está hecho un objeto.
#[derive(Clone)]
pub(super) struct Stuff {
    material: Material,
    nodes: Box<[Node]>,
    texture: Option<Arc<Texture>>,
    maps: Maps,
}

impl Stuff {
    pub fn of(object: &Object) -> Stuff {
        Stuff { material: object.material, nodes: object.nodes().into(), texture: object.texture.clone(), maps: object.maps.clone() }
    }

    pub fn put(&self, object: &mut Object, frame: u32) -> Result<(), String> {
        object.set_nodes(&self.nodes)?;
        object.paint(self.material, frame);
        (object.texture, object.maps) = (self.texture.clone(), self.maps.clone());
        Ok(())
    }

    /// Los mapas se comparan por su sitio: son los mismos si vienen del mismo archivo.
    pub fn is(&self, other: &Stuff) -> bool {
        let same = |a: &Option<Arc<Texture>>, b: &Option<Arc<Texture>>| match (a, b) {
            (Some(a), Some(b)) => Arc::ptr_eq(a, b),
            (None, None) => true,
            _ => false,
        };
        // La imagen solo se ve si el dibujo es ella.
        let image = self.material.pattern != Pattern::Image || same(&self.texture, &other.texture);
        self.material == other.material
            && self.nodes == other.nodes
            && image
            && same(&self.maps.relief, &other.maps.relief)
            && same(&self.maps.roughness, &other.maps.roughness)
            && same(&self.maps.metallic, &other.maps.metallic)
    }
}

/// Lo que enseña una tarjeta.
#[derive(Clone)]
enum Item {
    Stuff(Stuff),
    /// Una de `SHAPES`.
    Form(usize),
}

impl Item {
    fn is(&self, other: &Item) -> bool {
        match (self, other) {
            (Item::Stuff(a), Item::Stuff(b)) => a.is(b),
            (Item::Form(a), Item::Form(b)) => a == b,
            _ => false,
        }
    }
}

/// Un material de los que vienen hechos.
struct Ready {
    name: &'static str,
    /// Desde 1, como los botones del panel.
    group: u32,
    stuff: Stuff,
}

fn library() -> &'static [Ready] {
    static ALL: OnceLock<Vec<Ready>> = OnceLock::new();
    ALL.get_or_init(|| {
        let mut all = Vec::new();
        loop {
            let (mut name, mut group, mut material) = (Text::NONE, 0, Material::default());
            let empty = Node { op: 0, mode: 0, links: [u32::MAX; 6], values: [0.0; 12], at: [0.0; 2] };
            let mut nodes = [empty; MOST];
            // SAFETY: las estructuras son las del núcleo, que deja en ellas valores válidos; el
            // nombre está escrito en el programa y dura siempre.
            let (count, name) = unsafe {
                let count = edilpir_library(all.len(), &mut name, &mut group, &mut material, &mut nodes);
                (count, name.stay())
            };
            let Some(nodes) = nodes.get(..count as usize) else { return all };
            let stuff = Stuff { material, nodes: nodes.into(), texture: None, maps: Maps::default() };
            all.push(Ready { name, group: group + 1, stuff });
        }
    })
}

/// Le pone a un objeto uno de los que vienen hechos.
pub(super) fn dress(object: &mut Object, name: &str) {
    if let Some(ready) = library().iter().find(|m| m.name == name) {
        let _ = ready.stuff.put(object, 0);
    }
}

/// Dibuja bolas en una escena pequeña que solo tiene eso.
struct Painter {
    scene: Scene,
    renderer: Renderer,
    pool: Arc<Pool>,
}

impl Painter {
    fn new(pool: Arc<Pool>) -> Painter {
        let mut scene = Scene::default();
        scene.world.sun_azimuth = -0.75;
        scene.world.sun_elevation = 0.85;
        scene.world.sky_strength *= 0.7;
        scene.world.sun_strength *= 1.3;
        scene.add("Bola", Arc::new(sphere(1.0, 96, 48)), true);
        // Lo que se ve a través del cristal y en los reflejos.
        let floor = scene.add("Suelo", Arc::new(plane(16.0)), false);
        floor.transform.position = vec3(0.0, -1.0, 0.0);
        floor.material.color = [0.42; 3];
        floor.material.second = [0.12; 3];
        floor.material.pattern = Pattern::Checker;
        floor.material.pattern_scale = 1.6;
        floor.material.roughness = 0.8;
        Painter { scene, renderer: Renderer::new(pool.clone()), pool }
    }

    fn draw(&mut self, item: &Item, side: usize) -> Vec<u32> {
        match item {
            Item::Stuff(stuff) => self.ball(stuff, side),
            Item::Form(which) => self.form(*which, side),
        }
    }

    /// Una forma con luces de estudio. Lo de fuera se sabe por la profundidad.
    fn form(&mut self, which: usize, side: usize) -> Vec<u32> {
        let (_, mesh, smooth, _) = SHAPES[which];
        let mut scene = Scene::default();
        let object = scene.add("Forma", Arc::new(mesh()), smooth);
        object.material.color = [0.55, 0.57, 0.62];
        let half = 0.16;
        let mut orbit = crate::Orbit::framing(Scene::bounds(&scene.objects));
        orbit.rotate(0.0, 12.0);
        let mut camera = orbit.camera();
        let size = Scene::bounds(&scene.objects).map_or(1.0, |(low, high)| (high - low).length());
        let middle = Scene::bounds(&scene.objects).map_or(vec3(0.0, 0.0, 0.0), |(low, high)| (low + high) * 0.5);
        (camera.eye, camera.tan_half_fov) = (middle - camera.forward * (size * 0.52 / half), half);
        let list = instances(&scene, &HashSet::new(), &self.pool);
        let (mut image, mut sums, mut seen) = (Image::new(side, side), Vec::new(), vec![0; side * side]);
        for pass in 1..=PASSES {
            let shine = Shine { style: Style::Solid, world: None, pass, creases: true };
            self.renderer.far = Some(Vec::new());
            self.renderer.render_edited(&list, None, &camera, Options::default(), Some(&shine), &mut image);
            if let Some(far) = self.renderer.far.take() {
                seen.iter_mut().zip(far).for_each(|(n, z)| *n += (z > 0.0) as u32);
            }
            blend(&mut sums, image.pixels_mut(), pass);
        }
        image.pixels().iter().zip(seen).map(|(p, n)| p & 0xFFFFFF | (n * 255 / PASSES) << 24).collect()
    }

    /// Los píxeles, con la opacidad en el byte de arriba.
    fn ball(&mut self, stuff: &Stuff, side: usize) -> Vec<u32> {
        let ball = Shared::make_mut(&mut self.scene.objects[0]);
        // Lo que no se pueda calcular se ve sin nodos.
        let _ = stuff.put(ball, 0);
        ball.transform.rotation = vec3(0.35, 0.5, 0.0);
        let away = 6.0f32;
        let (forward, half) = (vec3(0.0, -0.26, -1.0).normalized(), 0.185f32);
        let right = vec3(1.0, 0.0, 0.0);
        let camera = Camera { eye: forward * -away, right, up: right.cross(forward), forward, tan_half_fov: half, near: 0.05 };
        let list = instances(&self.scene, &HashSet::new(), &self.pool);
        let (mut image, mut sums) = (Image::new(side, side), Vec::new());
        for pass in 1..=PASSES {
            let shine = Shine { style: Style::Material, world: Some(edilpir_pathtrace::world(&self.scene)), pass, creases: true };
            self.renderer.render_edited(&list, None, &camera, Options::default(), Some(&shine), &mut image);
            blend(&mut sums, image.pixels_mut(), pass);
        }
        // El borde de la bola, vista desde ahí: lo de fuera no se enseña.
        let middle = side as f32 * 0.5;
        let radius = (1.0 / (away * away - 1.0).sqrt()) / half * middle - 0.5;
        let cut = |(i, &p): (usize, &u32)| {
            let (x, y) = ((i % side) as f32 + 0.5 - middle, (i / side) as f32 + 0.5 - middle);
            let part = (radius - x.hypot(y) + 0.5).clamp(0.0, 1.0);
            p & 0xFFFFFF | ((part * 255.0) as u32) << 24
        };
        image.pixels().iter().enumerate().map(cut).collect()
    }
}

pub(super) struct Shelf {
    pub open: bool,
    rect: Rect,
    state: State,
    /// Las bolas ya dibujadas: de qué, su lado y sus píxeles.
    balls: Vec<(Item, usize, Vec<u32>)>,
    painter: Option<Painter>,
    /// La que se ha soltado sobre la vista, y dónde.
    dropped: Option<(Item, (i32, i32))>,
    /// La que se está arrastrando.
    ghost: (Vec<u32>, usize),
}

impl Default for Shelf {
    fn default() -> Self {
        let state = State { group: 0, offset: 0.0, wheel: 0.0, held: NONE, from: [0; 2], dragged: false };
        Shelf { open: false, rect: Rect::default(), state, balls: Vec::new(), painter: None, dropped: None, ghost: (Vec::new(), 0) }
    }
}

impl Shelf {
    pub fn contains(&self, at: (i32, i32)) -> bool {
        self.open && self.rect.contains(at)
    }

    pub fn wheel(&mut self, steps: f32) {
        self.state.wheel += steps;
    }

    fn find(&self, item: &Item, side: usize) -> Option<&Vec<u32>> {
        self.balls.iter().find(|(s, n, _)| *n == side && s.is(item)).map(|(.., pixels)| pixels)
    }

    /// La dibuja si no lo estaba.
    fn paint(&mut self, item: &Item, side: usize, pool: &Arc<Pool>) {
        if self.find(item, side).is_some() {
            return;
        }
        let pixels = self.painter.get_or_insert_with(|| Painter::new(pool.clone())).draw(item, side);
        if self.balls.len() >= MOST_KEPT {
            self.balls.remove(0);
        }
        self.balls.push((item.clone(), side, pixels));
    }
}

pub(super) fn height(text: usize, gap: i32) -> i32 {
    // SAFETY: solo hace cuentas.
    unsafe { edilpir_shelf_height(text as i32, gap) }
}

impl Editor {
    /// La bola del material de un objeto, para el panel de la derecha.
    pub(super) fn ball_of(&mut self, object: &Object, text: usize) -> (Vec<u32>, i32) {
        let side = text * 6;
        let stuff = Item::Stuff(Stuff::of(object));
        self.shelf.paint(&stuff, side, &self.pool);
        (self.shelf.find(&stuff, side).cloned().unwrap_or_default(), side as i32)
    }

    /// Devuelve si quedan bolas por dibujar y lo que se haya pedido.
    pub(super) fn draw_shelf(&mut self, ui: &mut Ui, r: Rect, gap: i32) -> (bool, Option<Request>) {
        self.shelf.rect = r;
        // SAFETY: solo hace cuentas.
        let side = unsafe { edilpir_ball_side(ui.font.height as i32) } as usize;
        let group = self.shelf.state.group;
        let mut list: Vec<(String, Item)> = Vec::new();
        if group == OF_SCENE {
            for object in &self.document.scene.objects {
                let stuff = Item::Stuff(Stuff::of(object));
                if list.len() < MOST_OF_SCENE && !list.iter().any(|(_, s)| s.is(&stuff)) {
                    list.push((object.name.to_string(), stuff));
                }
            }
        } else if group == MINE {
            list.extend(self.my_materials().into_iter().map(|(name, stuff)| (name, Item::Stuff(stuff))));
        } else if group == FORMS {
            list.extend(SHAPES.iter().enumerate().map(|(i, shape)| (shape.0.to_owned(), Item::Form(i))));
        } else {
            let chosen = library().iter().filter(|m| group == 0 || m.group == group);
            list.extend(chosen.map(|m| (m.name.to_owned(), Item::Stuff(m.stuff.clone()))));
        }
        let (start, mut left) = (Instant::now(), false);
        for (_, stuff) in &list {
            if start.elapsed() > BUDGET {
                left |= self.shelf.find(stuff, side).is_none();
            } else {
                self.shelf.paint(stuff, side, &self.pool);
            }
        }
        let pixels = |stuff: &Item| self.shelf.find(stuff, side).map_or(std::ptr::null(), |p| p.as_ptr());
        let cards: Vec<Card> = list.iter().map(|(name, stuff)| Card { name: name.as_str().into(), pixels: pixels(stuff) }).collect();
        let (shell, state, mut act) = (&mut self.shell, &mut self.shelf.state, Act::default());
        // SAFETY: las estructuras son las mismas en los dos lados, y los nombres y las bolas
        // viven hasta después de la llamada. Cada bola mide `side` por `side`.
        let hit = ui.native(|ui| unsafe { edilpir_shelf(ui, &r, gap, shell, state, cards.as_ptr(), cards.len(), &mut act) });
        if let Some((_, stuff)) = list.get(hit as usize) {
            match stuff.clone() {
                Item::Stuff(stuff) => self.put_material(stuff, None),
                Item::Form(which) => self.add_form(which, None),
            }
        }
        let state = &mut self.shelf.state;
        if let Some((_, stuff)) = list.get(state.held as usize).filter(|_| state.dragged)
            && ui.input.released
        {
            let at = ui.input.mouse();
            self.shelf.dropped = self.panes.whole.contains(at).then(|| (stuff.clone(), at));
            (state.held, state.dragged) = (NONE, false);
        }
        let ghost = list.get(state.held as usize).filter(|_| state.dragged).and_then(|(_, stuff)| self.shelf.find(stuff, side));
        self.shelf.ghost = (ghost.cloned().unwrap_or_default(), side);
        (left, self.obey(act))
    }

    /// Lo que se arrastra se ve por encima de todo.
    pub(super) fn draw_ghost(&self, ui: &mut Ui) {
        let (pixels, side) = &self.shelf.ghost;
        if !pixels.is_empty() {
            // SAFETY: mide `side` por `side`.
            ui.native(|ui| unsafe { edilpir_shelf_ghost(ui, pixels.as_ptr(), *side as i32) });
        }
    }

    /// Pone lo que se ha soltado en el objeto que haya debajo, o en ese sitio.
    pub(super) fn drop_item(&mut self) -> bool {
        let Some((item, at)) = self.shelf.dropped.take() else { return false };
        self.enter(at);
        match item {
            Item::Stuff(stuff) => match self.pick(at) {
                Some(id) => self.put_material(stuff, Some(id)),
                None => self.message = "Suelta el material encima de un objeto".into(),
            },
            Item::Form(which) => {
                let place = self.place_under(at);
                self.add_form(which, place);
            }
        }
        true
    }

    /// Dónde está lo que se ve en un punto de la vista: una superficie o, si no hay ninguna,
    /// el suelo.
    fn place_under(&mut self, (x, y): (i32, i32)) -> Option<Vec3> {
        let area = self.area;
        let (w, h) = (area.w.max(0) as usize, area.h.max(0) as usize);
        let (column, row) = (usize::try_from(x - area.x).ok()?, usize::try_from(y - area.y).ok()?);
        if column >= w || row >= h {
            return None;
        }
        let camera = self.orbit.camera();
        let scene = self.display();
        let kept = self.renderer.far.replace(Vec::new());
        let mut image = Image::new(w, h);
        self.renderer.render(&instances(&scene, &HashSet::new(), &self.pool), &camera, Options { ids: true, ..Default::default() }, &mut image);
        let far = std::mem::replace(&mut self.renderer.far, kept)?;
        let unit = 2.0 * camera.tan_half_fov / h as f32;
        let ray = camera.forward + camera.right * ((column as f32 + 0.5 - w as f32 * 0.5) * unit) - camera.up * ((row as f32 + 0.5 - h as f32 * 0.5) * unit);
        let seen = far.get(row * w + column).filter(|z| **z > 0.0).map(|z| camera.near / z);
        let away = seen.or_else(|| Some(-camera.eye.y / ray.y).filter(|t| *t > 0.0 && *t < 1000.0))?;
        Some(camera.eye + ray * away)
    }

    /// Añade una forma, apoyada en un sitio si se dice cuál.
    fn add_form(&mut self, which: usize, at: Option<Vec3>) {
        let (name, mesh, smooth, height) = SHAPES[which];
        self.add(name, mesh(), smooth, height);
        if let (Some(at), Some(id)) = (at, self.document.selection())
            && let Some(object) = self.document.scene.get_mut(id)
        {
            object.transform.position = at + vec3(0.0, height, 0.0);
        }
    }

    /// Cambia el material de un objeto, o el de todos los elegidos.
    fn put_material(&mut self, stuff: Stuff, id: Option<ObjectId>) {
        let ids = match id {
            Some(id) => HashSet::from([id]),
            None => match self.some_selected() {
                Some(ids) => ids,
                None => return,
            },
        };
        let frame = self.now();
        self.document.checkpoint();
        for object in self.document.scene.objects.iter_mut().filter(|o| ids.contains(&o.id)) {
            if let Err(error) = stuff.put(Shared::make_mut(object), frame) {
                self.message = error;
            }
        }
    }
}
