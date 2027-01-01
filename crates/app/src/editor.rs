//! Editor: estado, controles y dibujo de cada fotograma.
//!
//! No conoce la ventana. Recibe eventos, produce una imagen y pide lo que
//! necesita del exterior con `Request`, de modo que se puede probar sin pantalla.

mod panels;
mod panes;
mod physics;
mod combing;
mod curves;
mod sculpt;
mod sequence;
mod settings;
mod keep;
mod play;
mod start;
mod code;
mod shelf;
mod skeleton;
mod nodes;
mod timeline;
mod uv;
mod weights;

pub use sequence::Sequence;

mod links;
use crate::guests::{Guests, Sight};
use crate::orbit::native;
use crate::modeling::{EditState, Mode, Selection, Viewpoint, Spread};
use crate::{Orbit, file_name, instances, is_film, is_image, is_project, is_sound, load_texture, project};
use edilpir_geometry::{Crossing, Edge, EditMesh, Mesh, Solid, edge};
use edilpir_kernels::sculpt::Brush;
use edilpir_kernels::view::{center, Drag, Motion, MotionKind, Tool};
use edilpir_math::{Affine, Vec3, vec3};
use edilpir_kernels::compose::needs_depth;
use edilpir_kernels::shader::Node;
use edilpir_kernels::render::{Depth, Steps, blend, finish_view, polish};
use edilpir_pathtrace::{PathTracer, Waker};
use edilpir_platform::{Button, Event, Font, Key, Modifiers, Pointer, rasterize_font};
use panels::Menu;
use edilpir_raster::{Camera, Image, Instance, Mark, Options, Renderer, Shine, Style};
use edilpir_scene::{Document, ObjectId, Pattern, Scene, Shared, Transform};
use edilpir_kernels::reach::Piece;
use edilpir_kernels::tasks::Pool;
use edilpir_ui::{Canvas, Digits, Input, Rect, TEXT, Ui};
use std::collections::{HashMap, HashSet};
use std::f32::consts::TAU;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Muestras a las que el render en vivo se da por terminado.
const MAX_PASSES: u32 = 512;
/// Tiempo de trazado por fotograma: mantiene fluida la interfaz.
const BUDGET: Duration = Duration::from_millis(40);
/// Lo que tarda en girar la cámara hasta otra vista.
const FLIGHT: Duration = Duration::from_millis(180);
const DOUBLE_CLICK: Duration = Duration::from_millis(400);
const MAX_SUBDIVIDED: usize = 4_000_000;
const AXES: [Vec3; 3] = [vec3(1.0, 0.0, 0.0), Vec3::Y, vec3(0.0, 0.0, 1.0)];
const AXIS_COLORS: [u32; 3] = [0xEB4655, 0x6CC04A, 0x4682F5];

/// Lo que el editor necesita de la ventana.
#[derive(Clone, Debug, PartialEq)]
pub enum Request {
    New,
    /// Una escena de las de la pantalla de inicio.
    Begin(u32),
    /// Abrir lo que se salvó de un cierre inesperado.
    Rescue,
    Open,
    /// Abrir un proyecto concreto.
    OpenPath(PathBuf),
    Save,
    SaveAs,
    ExportImage,
    ExportModel,
    /// Elegir dónde guardar la animación, imagen a imagen.
    ExportSequence,
    /// Hacer de la escena un programa que se abre solo.
    ExportGame,
    /// Preguntar si se ejecutan los scripts que trae el proyecto, para jugar.
    RunScripts,
    /// Elegir un sonido para la animación.
    OpenSound,
    /// Elegir una imagen o un vídeo para el montaje.
    OpenClip,
    /// Elegir una imagen para el material.
    OpenTexture(Slot),
    Close,
}

/// Para qué sirve una imagen de un material.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Slot {
    Color,
    Relief,
    Roughness,
    Metallic,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Axis {
    Free,
    World(usize),
    /// Dirección propia, como la normal de lo que se extruye.
    Along(Vec3),
}

impl Axis {
    fn direction(self) -> Option<Vec3> {
        match self {
            Axis::Free => None,
            Axis::World(i) => Some(AXES[i]),
            Axis::Along(d) => Some(d),
        }
    }
}

/// Transformación en curso: sigue al ratón hasta confirmar o cancelar.
struct Modal {
    tool: Tool,
    axis: Axis,
    start: (i32, i32),
    /// Centro de la transformación, en el mundo.
    pivot: Vec3,
    /// Valor escrito, que manda sobre el ratón.
    typed: Digits,
    /// Agarrada en la vista: termina al soltar el botón.
    held: Option<Held>,
    /// Lo último que se ha hecho a la malla y con cuántos segmentos, para no repetirlo
    /// si el ratón no se ha movido.
    done: Option<(Motion, usize, f32)>,
    target: Target,
}

impl Modal {
    /// Hasta dónde llega la influencia, si la hay.
    fn reach(&self) -> Option<f32> {
        match &self.target {
            Target::Elements(e) => e.pull.as_ref().map(|p| p.radius),
            Target::Objects(_) => None,
        }
    }
}

/// Mover lo elegido se lleva lo de alrededor. Se recuerda de una vez para otra.
#[derive(Clone, Copy, Debug, Default)]
struct Pull {
    on: bool,
    /// En el mundo; 0 hasta que se usa.
    radius: f32,
}

/// Lo que se lleva una transformación en curso.
struct Pulled {
    radius: f32,
    /// Con los elegidos, en orden, y cuánto se mueve cada uno.
    vertices: Vec<u32>,
    weights: Vec<f32>,
}

#[derive(Clone, Copy, Debug)]
struct Held {
    shift: bool,
}

enum Target {
    Objects(HashMap<ObjectId, Transform>),
    Elements(Box<Elements>),
}

/// Parte de una malla que se está transformando.
struct Elements {
    /// Antes de empezar, para cancelar o detectar que no ha cambiado nada.
    original: EditMesh,
    selection: Selection,
    /// Punto de partida: `original`, o ya extruida.
    base: EditMesh,
    /// Lo seleccionado en `base`.
    vertices: Vec<u32>,
    faces: Vec<usize>,
    edges: Vec<Edge>,
    pull: Option<Pulled>,
    to_world: Affine,
    to_local: Affine,
}

/// Corte recto a medio trazar.
struct Knife {
    /// Primer extremo, en píxeles de la vista.
    start: Option<(f32, f32)>,
    through: bool,
}

/// Botón pulsado sobre la vista.
#[derive(Clone, Copy, Debug)]
struct Press {
    button: Button,
    start: (i32, i32),
    shift: bool,
    /// Traza un recuadro de selección en vez de girar.
    boxing: bool,
    dragging: bool,
    /// Si es sobre la bola de ejes, la vista que se pide.
    ball: Option<Option<panels::Standpoint>>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Stage {
    /// Imagen rápida a media resolución.
    Preview,
    Full,
}

/// Render en vivo y la escena y vista a las que corresponde.
struct Live {
    tracer: PathTracer,
    scene: Option<Scene>,
    frame: u32,
    nodes: Vec<Node>,
    view: Option<(Camera, usize, usize)>,
    stage: Stage,
    preview: Image,
    denoise: bool,
    stale: bool,
    preparing: bool,
}

pub struct Editor {
    pub document: Document,
    pub path: Option<PathBuf>,
    /// Resultado de la última acción, en la barra de estado.
    pub message: String,
    orbit: Orbit,
    renderer: Renderer,
    live: Live,
    is_live: bool,
    /// Cómo se ilumina la vista cuando no es un render.
    style: Style,
    taste: settings::Taste,
    /// Lo que se mueve va a pasos exactos. Con Ctrl, al revés.
    magnet: bool,
    pull: Pull,
    ctrl: bool,
    /// Dónde se guardan las preferencias, y lo último que se escribió.
    kept: Option<(PathBuf, [u32; 11])>,
    keep: keep::Kept,
    start: start::Start,
    /// Presente mientras se juega.
    game: Option<Box<play::Game>>,
    /// Este programa es un juego, sin editor.
    alone: bool,
    shelf: shelf::Shelf,
    code: code::Coder,
    font: Font,
    view: Image,
    /// Lo que se pone encima de la escena, y la vista con ello.
    montage: crate::montage::Montage,
    /// Lo que usan los nodos de la composición, de la vista activa.
    guests: Guests,
    mounted: Image,
    is_mounted: bool,
    frame: Vec<u32>,
    area: Rect,
    panes: panes::Panes,
    input: Input,
    modal: Option<Modal>,
    /// Presente en modo edición; siempre del objeto seleccionado.
    edit: Option<EditState>,
    /// Presente en modo escultura, que excluye el de edición.
    sculpt: Option<sculpt::Sculpt>,
    brush: Brush,
    /// Presente mientras se peina, que excluye los demás modos.
    combing: Option<combing::Combing>,
    curves: curves::State,
    /// Presente en modo esqueleto, que excluye los otros dos.
    skeleton: Option<skeleton::Skeleton>,
    joints: skeleton::Settings,
    strip: timeline::Strip,
    /// Lo que está sonando mientras se reproduce.
    player: Option<edilpir_platform::Player>,
    /// Los sonidos que se mezclaron para ello.
    heard: [edilpir_scene::Sound; edilpir_scene::MOST_SOUNDS],
    graph: nodes::Graph,
    physics: physics::State,
    links: links::State,
    sequence: Option<Sequence>,
    pool: Arc<Pool>,
    press: Option<Press>,
    /// El próximo arrastre será un recuadro.
    box_armed: bool,
    /// Del bisel; se recuerda para el siguiente.
    segments: usize,
    knife: Option<Knife>,
    /// Cortar también lo que no se ve; se recuerda para el siguiente.
    knife_through: bool,
    /// Hay un control del panel modificando la escena.
    editing: bool,
    side: panels::Side,
    shell: panels::Shell,
    /// Centro de lo elegido, donde se pone lo que lo transforma.
    pivot: Option<Vec3>,
    /// Cambio de vista en marcha: cuándo empezó, de dónde sale y adónde va.
    flight: Option<(Instant, [f32; 6], [f32; 6])>,
    /// El último clic, para saber si el siguiente es doble.
    last_press: Option<(Instant, (i32, i32))>,
    /// Lo que elige el doble clic en curso al editar una malla.
    double: Option<Spread>,
    /// Lo que muestra `view` y lo que se tardó en dibujar, si no es un render.
    shown: Option<(Shown, f32)>,
    soft: Soft,
}

/// Las veces que se ha dibujado la misma vista mientras nada cambia. La media de todas sale
/// sin dientes de sierra ni grano.
#[derive(Default)]
struct Soft {
    sums: Vec<[u16; 4]>,
    count: u32,
    /// La imagen antes de suavizar sus bordes.
    room: Vec<u32>,
}

/// Cuántas se suman: la de materiales tiene más que promediar.
const SOFT_PASSES: u32 = 16;
const MATERIAL_PASSES: u32 = 48;

/// Todo lo que determina el dibujo de la vista de trabajo.
#[derive(PartialEq)]
struct Shown {
    scene: Scene,
    /// Fotograma, si la composición puede depender de él.
    frame: u32,
    /// Dónde cae lo del montaje.
    stage: crate::montage::Stage,
    selected: HashSet<ObjectId>,
    camera: Camera,
    size: (usize, usize),
    edit: Option<(ObjectId, Mode, Selection)>,
    /// Hueso cuyos pesos se ven.
    bone: Option<usize>,
    /// El que se ve entero aunque otros lo corten.
    shaped: Option<ObjectId>,
    style: Style,
    /// Los rincones, y si se ve la cuadrícula.
    how: (bool, bool),
}

impl Editor {
    pub fn new(scene: Scene) -> Editor {
        let pool = Arc::new(Pool::with_all_cores());
        Editor {
            orbit: Orbit::framing(Scene::bounds(&scene.objects)),
            document: Document::new(scene),
            path: None,
            message: String::new(),
            renderer: Renderer::new(pool.clone()),
            live: Live {
                tracer: PathTracer::new(pool.clone()),
                scene: None,
                frame: 0,
                nodes: Vec::new(),
                view: None,
                stage: Stage::Preview,
                preview: Image::default(),
                denoise: true,
                stale: false,
                preparing: false,
            },
            is_live: false,
            style: Style::Solid,
            taste: settings::Taste::default(),
            magnet: false,
            pull: Pull::default(),
            ctrl: false,
            kept: None,
            keep: keep::Kept::default(),
            start: start::Start::default(),
            game: None,
            alone: false,
            shelf: shelf::Shelf::default(),
            code: code::Coder::default(),
            font: Font::default(),
            view: Image::default(),
            frame: Vec::new(),
            area: Rect::default(),
            panes: panes::Panes::default(),
            input: Input::default(),
            modal: None,
            edit: None,
            sculpt: None,
            brush: Brush::default(),
            combing: None,
            curves: curves::State::default(),
            skeleton: None,
            joints: skeleton::Settings::default(),
            montage: Default::default(),
            guests: Guests::default(),
            mounted: Image::default(),
            is_mounted: false,
            strip: timeline::Strip::default(),
            player: None,
            heard: Default::default(),
            graph: nodes::Graph::default(),
            physics: physics::State::default(),
            links: links::State::default(),
            sequence: None,
            pool,
            press: None,
            box_armed: false,
            segments: 1,
            knife: None,
            knife_through: false,
            editing: false,
            side: panels::Side::default(),
            shell: panels::Shell::default(),
            pivot: None,
            flight: None,
            last_press: None,
            double: None,
            shown: None,
            soft: Soft::default(),
        }
    }

    /// Sustituye el documento, sin comprobar cambios pendientes.
    pub fn replace(&mut self, scene: Scene, path: Option<PathBuf>) {
        self.frame_all(Scene::bounds(&scene.objects));
        self.forget_code();
        self.document = Document::new(scene);
        self.path = path;
        self.modal = None;
        self.edit = None;
        self.sculpt = None;
        self.combing = None;
        self.skeleton = None;
        self.knife = None;
        self.editing = false;
        self.side.scroll = 0;
        self.shell.menu = Menu::None;
        self.shell.name(None);
        self.strip.stop();
        self.go_to(0);
    }

    pub fn title(&self) -> String {
        if self.alone {
            return self.path.as_deref().map_or_else(String::new, file_name);
        }
        let name = self.path.as_deref().map_or("Sin título".into(), file_name);
        let mark = if self.document.has_unsaved_changes() { "*" } else { "" };
        format!("{name}{mark} - Edilpir")
    }

    /// Aviso para pedir un fotograma cuando termine un trabajo en segundo plano.
    pub fn set_waker(&mut self, waker: Waker) {
        self.live.tracer.set_waker(waker.clone());
        self.physics.waker = Some(waker);
    }

    /// Si el render en vivo espera a que se preparen las mallas.
    pub fn is_preparing(&self) -> bool {
        self.live.preparing
    }

    /// Imagen actual de la vista principal, sin interfaz.
    pub fn view(&self) -> &Image {
        self.main_view()
    }

    /// La última imagen, por filas del ancho con que se pidió.
    pub fn frame(&self) -> &[u32] {
        &self.frame
    }

    // ------------------------------------------------------------- eventos

    pub fn event(&mut self, event: Event) -> Option<Request> {
        if self.game.is_some() {
            return self.play_event(event);
        }
        self.sync_modes();
        match event {
            Event::MouseMove { x, y, modifiers } => {
                self.ctrl = modifiers.ctrl;
                self.mouse_move((x, y), modifiers.shift);
            }
            Event::MouseDown { button, x, y, modifiers } => {
                self.mouse_down(button, (x, y), modifiers);
            }
            Event::MouseUp { button, x, y } => {
                self.input.mouse = [x, y];
                self.input.released |= button == Button::Left;
                if button == Button::Left {
                    self.end_stroke(true);
                }
                if button == Button::Left
                    && let Some(Modal { held: Some(held), start, .. }) = self.modal
                {
                    // Sin arrastrar es un clic: elige lo que hay debajo.
                    let moved = is_far(start, (x, y));
                    self.finish_modal(moved);
                    if !moved {
                        self.click((x, y), held.shift);
                    }
                }
                if let Some(press) = self.press.take_if(|p| p.button == Button::Right && button == Button::Right)
                    && !press.dragging
                {
                    self.context_menu((x, y));
                }
                if let Some(press) = self.press.take_if(|p| p.button == button)
                    && button == Button::Left
                {
                    if let Some(from) = press.ball {
                        if let Some(from) = from.filter(|_| !press.dragging) {
                            self.look_from(from);
                        }
                    } else if !press.dragging {
                        self.click((x, y), press.shift);
                    } else if press.boxing {
                        self.select_box(press.start, (x, y), press.shift);
                    }
                }
            }
            Event::Wheel(steps, modifiers) => {
                self.enter(self.input.mouse());
                let bevel = self.modal.as_ref().is_some_and(|m| m.tool == Tool::Bevel);
                if self.shell.is_open() {
                    // Lo que se ve no debe moverse debajo de un menú.
                } else if self.knife.as_ref().is_some_and(|k| k.start.is_some()) {
                    // Al cambiar la vista, el primer punto quedaría en otro sitio.
                } else if bevel {
                    self.change_segments(steps);
                } else if self.modal.as_ref().is_some_and(|m| m.reach().is_some()) {
                    self.change_reach(steps);
                } else if self.has_brush() && modifiers.shift {
                    self.brush.resize(steps);
                } else if self.strip.contains(self.input.mouse()) {
                    let wheel = &mut self.strip.panel.wheel;
                    *(if modifiers.shift { &mut wheel[1] } else { &mut wheel[0] }) += steps;
                } else if self.code.contains(self.input.mouse()) {
                    self.code.wheel(steps, modifiers.shift);
                } else if self.shelf.contains(self.input.mouse()) {
                    self.shelf.wheel(steps);
                } else if self.graph.contains(self.input.mouse()) {
                    self.graph.wheel(steps, modifiers.shift);
                } else if self.area.contains(self.input.mouse()) {
                    self.flight = None;
                    self.orbit.zoom(steps);
                } else if self.side.map.rect.contains(self.input.mouse()) {
                    if self.modal.is_none() {
                        self.side.map.wheel += steps;
                    }
                } else {
                    self.side.wheel += steps;
                }
            }
            // Solo sirven para jugar.
            Event::Key(Key::Shift, _) | Event::KeyUp(_) | Event::Turn { .. } | Event::Blur => {}
            Event::Key(key, modifiers) if self.code_key(key, modifiers.ctrl, modifiers.shift) => {}
            Event::Key(key, modifiers) => return self.key(key, modifiers.ctrl, modifiers.shift),
            Event::Text(letter) if self.shell.filtering => self.shell.filter.add(letter),
            Event::Text(letter) if self.is_coding() => self.type_code(letter),
            Event::Text(letter) => {
                if self.shell.naming().is_some() || self.shell.menu == Menu::Search {
                    self.shell.words.add(letter);
                    self.shell.chosen = 0;
                }
            }
            Event::FileDropped(path) if is_project(&path) => return Some(Request::OpenPath(path)),
            // Con la animación a la vista y nada elegido, una imagen es para el montaje.
            Event::FileDropped(path) if is_film(&path) || (is_image(&path) && self.strip.open && self.document.selected().is_empty()) => {
                self.add_clip(&path)
            }
            Event::FileDropped(path) if is_image(&path) => self.set_texture(&path, Slot::Color),
            Event::FileDropped(path) if is_sound(&path) => self.add_sound(&path),
            Event::FileDropped(path) => self.import(&path),
            Event::CloseRequested => return Some(Request::Close),
            Event::Redraw => {}
        }
        None
    }

    fn mouse_down(&mut self, button: Button, at: (i32, i32), modifiers: Modifiers) {
        self.enter(at);
        self.input.fine = modifiers.shift;
        self.input.mouse = at.into();
        // Lo recorrido hasta llegar aquí no es parte del arrastre.
        self.input.drag = [0.0; 2];
        let again = |(time, last): (Instant, _)| time.elapsed() < DOUBLE_CLICK && !is_far(last, at);
        self.input.twice = button == Button::Left && self.last_press.is_some_and(again);
        self.double = self.input.twice.then_some(if modifiers.ctrl { Spread::Ring } else { Spread::Loop });
        self.last_press = (button == Button::Left && !self.input.twice).then(|| (Instant::now(), at));
        // Pulsar en cualquier sitio acepta el nombre que se escribía.
        self.finish_naming();
        self.shell.filtering = false;
        self.focus_code(at);
        if self.shell.is_open() {
            if button == Button::Left {
                self.input.pressed = true;
            } else {
                self.shell.menu = Menu::None;
            }
            return;
        }
        if self.modal.is_some() {
            self.finish_modal(button != Button::Right);
            if self.panes.whole.contains(at) {
                return;
            }
        }
        if self.knife.is_some() {
            if button == Button::Left && self.area.contains(at) {
                return self.knife_point(at);
            }
            self.knife = None;
            if self.panes.whole.contains(at) {
                return;
            }
        }
        if self.is_stroking() {
            if self.panes.whole.contains(at) {
                return;
            }
            self.end_stroke(true);
        }
        if self.area.contains(at) {
            self.input.commit_typing();
            if button == Button::Left && self.choose_style() {
                return;
            }
            self.flight = None;
            let ball = if button == Button::Left { self.ball() } else { None };
            let free = !modifiers.ctrl && !self.box_armed && ball.is_none();
            if button == Button::Left && ball.is_none() && self.grab_knot(at, modifiers) {
                return;
            }
            if button == Button::Left
                && free
                && let Some((tool, axis)) = self.grip()
            {
                self.start_modal(tool);
                if let Some(modal) = &mut self.modal {
                    (modal.axis, modal.held) = (axis, Some(Held { shift: modifiers.shift }));
                }
                return;
            }
            if button == Button::Left && ball.is_none() && {
                self.start_stroke(at, modifiers) || self.start_painting(at, modifiers) || self.start_combing(at, modifiers) || self.grab_joint(at)
            } {
                return;
            }
            let modifiers = Modifiers { ctrl: modifiers.ctrl && !self.is_shaping(), ..modifiers };
            let boxing = button == Button::Left && ball.is_none() && (modifiers.ctrl || self.box_armed);
            self.box_armed &= !boxing;
            self.press.get_or_insert(Press {
                button,
                start: at,
                shift: modifiers.shift,
                boxing,
                dragging: false,
                ball,
            });
        } else if button == Button::Left {
            self.input.pressed = true;
        }
    }

    fn mouse_move(&mut self, at: (i32, i32), shift: bool) {
        self.enter(at);
        let last = self.input.mouse();
        self.input.mouse = at.into();
        let (dx, dy) = ((at.0 - last.0) as f32, (at.1 - last.1) as f32);
        self.input.drag[0] += dx;
        self.input.drag[1] += dy;
        self.input.fine = shift;
        if self.modal.is_some() {
            // Se aplica al dibujar: entre dos fotogramas el ratón avisa muchas veces.
        } else if let Some(press) = &mut self.press {
            press.dragging |= is_far(press.start, at);
            if !press.dragging || press.boxing {
                return;
            }
            // Las que miran de frente a un eje no giran: se arrastran.
            if press.button == Button::Right || (shift && press.ball.is_none()) || self.panes.is_side() {
                self.orbit.pan(dx, dy, self.area.h as f32);
            } else {
                self.orbit.rotate(dx, dy);
            }
        }
    }

    fn key(&mut self, key: Key, ctrl: bool, shift: bool) -> Option<Request> {
        // Dos clics con una tecla en medio no son un doble clic.
        self.last_press = None;
        if self.shell.naming().is_some() {
            match key {
                Key::Escape => self.shell.name(None),
                Key::Enter | Key::Tab => self.finish_naming(),
                _ => self.shell.key(key),
            }
            return None;
        }
        if self.shell.is_open() {
            if self.shell.menu == Menu::Ring && key == Key::Char('W') {
                self.shell.menu = Menu::None;
            }
            self.shell.key(key);
            return None;
        }
        if self.shell.filtering {
            self.shell.filter_key(key);
            return None;
        }
        // Al escribir un valor, el teclado numérico da cifras; si no, cambia la vista.
        let key = match key {
            Key::Pad(c) if self.modal.is_some() || self.input.is_typing() => Key::Char(c),
            Key::Pad(c) => {
                if self.knife.is_none() && self.press.is_none() {
                    let side = |i: usize| panels::STANDPOINTS[i + ctrl as usize];
                    match c {
                        '1' => self.look_from(side(0)),
                        '3' => self.look_from(side(2)),
                        '7' => self.look_from(side(4)),
                        '5' => self.main_orbit_mut().toggle_flat(),
                        '.' => self.focus(),
                        _ => {}
                    }
                }
                return None;
            }
            key => key,
        };
        if let Some(knife) = &mut self.knife {
            match key {
                Key::Escape => self.knife = None,
                Key::Char('T') => {
                    knife.through = !knife.through;
                    self.knife_through = knife.through;
                }
                _ => {}
            }
            return None;
        }
        // Mientras se arrastra un recuadro, la selección y los objetos no cambian.
        if self.press.is_some_and(|p| p.boxing) || (self.box_armed && key == Key::Escape) {
            if key == Key::Escape {
                self.press.take_if(|p| p.boxing);
                self.box_armed = false;
            }
            return None;
        }
        if let Some(modal) = &mut self.modal {
            match key {
                Key::Escape => self.finish_modal(false),
                Key::Enter => self.finish_modal(true),
                Key::Char(c @ 'X'..='Z') => {
                    let axis = Axis::World(c as usize - 'X' as usize);
                    modal.axis = if modal.axis == axis { Axis::Free } else { axis };
                    self.apply_modal();
                }
                _ if modal.typed.key(key) => self.apply_modal(),
                _ => {}
            }
            return None;
        }
        if self.input.is_typing() {
            if !ctrl {
                self.input.type_key(key);
                return None;
            }
            self.input.cancel_typing();
        }
        if self.is_stroking() {
            if key == Key::Escape {
                self.end_stroke(false);
            }
            return None;
        }
        if key == Key::Escape && self.sequence.is_some() {
            self.cancel_sequence();
            return None;
        }
        // Un deslizador en uso ya tiene abierto un paso de historial.
        if self.input.is_dragging() {
            return None;
        }
        if !ctrl && key == Key::Char('C') && !self.is_shaping() {
            self.box_armed = true;
            return None;
        }
        match key {
            Key::F2 => {
                self.start_naming(self.document.selection());
                return None;
            }
            Key::F5 => {
                return self.start_game();
            }
            Key::F4 => {
                self.toggle_code();
                return None;
            }
            Key::F3 => {
                self.shell.open(Menu::Search, (0, 0));
                return None;
            }
            Key::Char('W') if !ctrl => {
                let at = self.input.mouse();
                self.shell.open(Menu::Ring, at);
                return None;
            }
            Key::Left | Key::Right => {
                let last = self.document.scene.timeline.end;
                self.strip.stop();
                self.go_to(self.now().saturating_add_signed(if key == Key::Left { -1 } else { 1 }).min(last));
                return None;
            }
            Key::Up | Key::Down => return None,
            _ => {}
        }
        if !ctrl && (self.knot_key(key) || self.edit_key(key) || self.sculpt_key(key) || self.comb_key(key) || self.skeleton_key(key)) {
            return None;
        }
        if ctrl && self.edit.is_some() {
            let how = match key {
                Key::Char('+') => Some(Spread::Grow),
                Key::Char('-') => Some(Spread::Shrink),
                Key::Char('L') => Some(Spread::Linked),
                Key::Char('I') => Some(Spread::Invert),
                _ => None,
            };
            if let Some(how) = how {
                self.spread(how);
                return None;
            }
        }
        match (key, ctrl) {
            (Key::End, _) if self.edit.is_none() && !self.is_shaping() => self.drop_down(),
            (Key::Char(','), true) => self.shell.open(Menu::Settings, (0, 0)),
            (Key::Char('Z'), true) if shift => self.step_history(false),
            (Key::Char('Z'), true) => self.step_history(true),
            (Key::Char('Y'), true) => self.step_history(false),
            (Key::Char('N'), true) => return Some(Request::New),
            (Key::Char('O'), true) => return Some(Request::Open),
            (Key::Char('S'), true) if shift => return Some(Request::SaveAs),
            (Key::Char('S'), true) => return Some(Request::Save),
            (Key::Char('H'), true) => self.show_all(),
            (Key::Char('C'), true) if self.edit.is_none() && !self.is_shaping() => {
                self.copy();
            }
            (Key::Char('X'), true) if self.edit.is_none() && !self.is_shaping() => self.cut_out(),
            (Key::Char('V'), true) if self.edit.is_none() && !self.is_shaping() => self.paste(),
            (Key::Char('+'), true) if self.edit.is_none() && !self.is_shaping() => self.combine(Solid::Join),
            (Key::Char('-'), true) if self.edit.is_none() && !self.is_shaping() => self.combine(Solid::Subtract),
            (Key::Char('-'), _) if shift && self.edit.is_none() && !self.is_shaping() => self.link(Solid::Subtract),
            (Key::Char('A'), true) if self.edit.is_none() && !self.is_shaping() => self.apply_scale(),
            (Key::Char('G'), true) if self.edit.is_none() && !self.is_shaping() => self.group(),
            (Key::Char('P'), true) if self.edit.is_none() && !self.is_shaping() => {
                if shift { self.release() } else { self.adopt(None) }
            }
            (_, true) => {}
            (Key::Char('A'), _) if shift => {
                let at = self.input.mouse();
                self.shell.open(Menu::Add, at);
            }
            (Key::Char('H'), _) if shift => self.hide(),
            (Key::Tab, _) if shift => self.magnet = !self.magnet,
            (Key::Tab, _) => self.toggle_edit(),
            (Key::Char('E'), _) => self.toggle_sculpt(),
            (Key::Char('H'), _) => self.toggle_skeleton(),
            (Key::Char('P'), _) => self.toggle_comb(),
            (Key::Char('I'), _) => self.insert_key(),
            (Key::Space, _) => self.toggle_playback(),
            (Key::Char('G'), _) => self.start_modal(Tool::Move),
            (Key::Char('R'), _) => self.start_modal(Tool::Rotate),
            (Key::Char('S'), _) => self.start_modal(Tool::Scale),
            (Key::Char('D'), _) if shift => self.duplicate(),
            (Key::Char('X') | Key::Delete, _) => self.delete(),
            (Key::Char('A'), _) => self.select_all(),
            (Key::Char('Q'), _) => self.toggle_split(),
            (Key::Char('N'), _) => self.toggle_nodes(shift as u32),
            (Key::Char('V'), _) => self.is_live = !self.is_live,
            (Key::Char('Z'), _) => self.set_style(match self.style {
                // Al salir del render se vuelve a lo que había.
                old if self.is_live => old,
                Style::Solid => Style::Material,
                Style::Material => Style::Wire,
                Style::Wire => Style::Solid,
            }),

            (Key::Char('M'), _) if shift => self.shelf.open = !self.shelf.open,
            (Key::Char('F') | Key::Home, _) => self.focus(),
            (Key::F12, _) => return Some(Request::ExportImage),
            (Key::Escape, _) => self.document.select(None),
            _ => {}
        }
        None
    }

    // ------------------------------------------------------------ acciones

    fn step_history(&mut self, back: bool) {
        let done = if back { self.document.undo() } else { self.document.redo() };
        self.message = match (back, done) {
            (true, true) => "Deshecho",
            (false, true) => "Rehecho",
            (true, false) => "Nada que deshacer",
            (false, false) => "Nada que rehacer",
        }
        .into();
    }

    /// Todos, o ninguno si ya había alguno.
    fn select_all(&mut self) {
        let all = self.document.selection().is_none();
        let seen = self.document.scene.objects.iter().filter(|o| all && !o.hidden);
        let ids: Vec<_> = seen.map(|o| o.id).collect();
        self.document.select_all(ids);
    }

    /// Los objetos elegidos. Si no hay ninguno, lo dice.
    fn some_selected(&mut self) -> Option<HashSet<ObjectId>> {
        let ids = self.document.selected();
        if ids.is_empty() {
            self.message = "Selecciona antes un objeto".into();
            return None;
        }
        Some(ids)
    }

    /// El objeto activo y su malla de partida. Si no hay ninguno, lo dice.
    fn chosen_mesh(&mut self) -> Option<(ObjectId, Arc<Mesh>)> {
        let id = self.some_selected().and_then(|_| self.document.selection())?;
        Some((id, self.document.scene.get(id)?.base().clone()))
    }

    /// Pasa la escala de lo elegido a sus mallas, que quedan igual a la vista.
    fn apply_scale(&mut self) {
        let Some(ids) = self.some_selected() else { return };
        self.document.checkpoint();
        let (mut changed, mut problem) = (false, None);
        let stretched = self.document.scene.objects.iter().filter(|o| ids.contains(&o.id) && !o.is_unscaled());
        let stretched: Vec<_> = stretched.map(|o| (o.id, o.name.to_string())).collect();
        for (id, name) in stretched {
            match self.document.scene.apply_scale(id) {
                Ok(()) => changed = true,
                Err(error) => problem = Some(format!("{name}: {error}")),
            }
        }
        if !changed {
            self.document.rollback();
        }
        self.message = problem.unwrap_or_else(|| {
            if changed { "Escala aplicada a la malla" } else { "La escala ya es 1" }.into()
        });
    }

    /// Suma, resta o deja lo común de los demás elegidos en el activo, que es el último
    /// que se eligió. Los otros desaparecen.
    fn combine(&mut self, how: Solid) {
        let ids = self.document.selected();
        let Some(active) = self.document.selection().filter(|_| ids.len() > 1) else {
            self.message = "Elige dos o más objetos: el resultado queda en el último".into();
            return;
        };
        let scene = &self.document.scene;
        let Some(own) = scene.get(active) else { return };
        let problem = if !own.motion.is_empty() || scene.objects.iter().any(|o| ids.contains(&o.id) && !o.bones().is_empty()) {
            Some("Los objetos animados o con huesos no se pueden combinar")
        } else if own.transform.matrix().inverse().is_none() {
            Some("El objeto está aplastado: tiene escala cero")
        } else {
            None
        };
        if let Some(problem) = problem {
            self.message = problem.into();
            return;
        }
        let start = Instant::now();
        let to_local = own.transform.matrix().inverse().unwrap();
        // Cada uno, con las piezas que lo cortan sin aplicar, que se van con él.
        let mut spent: HashSet<ObjectId> = ids.iter().flat_map(|&id| scene.cutters(id)).chain(ids.iter().copied()).collect();
        spent.remove(&active);
        let combine = || {
            let (mut mesh, mut open) = (scene.solved(active)?, 0);
            for other in scene.objects.iter().filter(|o| ids.contains(&o.id) && o.id != active) {
                let place = to_local * other.transform.matrix();
                let (new, left) = mesh.combined(&*scene.solved(other.id)?, &place, how)?;
                (mesh, open) = (Arc::new(new), open + left);
            }
            Ok((mesh, open))
        };
        let (mesh, open) = match combine() {
            Ok(done) => done,
            Err(error) => {
                let error: String = error;
                self.message = error;
                return;
            }
        };
        if mesh.face_count() == 0 {
            self.message = "No queda nada: los objetos no coinciden o se anulan".into();
            return;
        }
        self.document.checkpoint();
        let done = self.document.scene.get_mut(active).unwrap().replace_mesh(mesh);
        if let Err(error) = done {
            self.document.rollback();
            self.message = error;
            return;
        }
        self.document.scene.objects.retain(|o| !spent.contains(&o.id));
        self.document.select(Some(active));
        let what = match how {
            Solid::Join => "Unidos",
            Solid::Subtract => "Restados",
            Solid::Intersect => "Solo lo común de",
        };
        let note = if open > 0 { "; hay bordes abiertos" } else { "" };
        self.message = format!("{what} {} objetos en {:.0} ms{note}", ids.len(), start.elapsed().as_secs_f64() * 1e3);
    }

    // ---- nombres y objetos ocultos

    fn start_naming(&mut self, id: Option<ObjectId>) {
        match id.and_then(|id| self.document.scene.get(id)) {
            Some(object) => self.shell.name(Some((object.id, &object.name))),
            None => self.message = "Selecciona antes un objeto".into(),
        }
    }

    /// Pone el nombre escrito. Uno vacío no cambia nada.
    fn finish_naming(&mut self) {
        let Some(id) = self.shell.naming() else { return };
        let name = self.shell.words.trim().to_owned();
        self.shell.name(None);
        if id == timeline::TITLE {
            return self.finish_title(&name);
        }
        if !name.is_empty() && self.document.scene.get(id).is_some_and(|o| *o.name != *name) {
            self.document.checkpoint();
            let Some(object) = self.document.scene.get_mut(id) else { return };
            object.name = name.as_str().into();
            if let Some(letters) = object.letters().copied() {
                let Some(mut own) = self.document.scene.share(id) else { return };
                if !self.write(Shared::make_mut(&mut own), letters) {
                    return self.document.rollback();
                }
                if let Some(old) = self.document.scene.objects.iter_mut().find(|o| o.id == id) {
                    *old = own;
                }
            }
        }
    }

    fn hide(&mut self) {
        let Some(mut ids) = self.some_selected() else { return };
        ids.extend(self.document.scene.descendants(&ids));
        self.document.checkpoint();
        for object in self.document.scene.objects.iter_mut().filter(|o| ids.contains(&o.id)) {
            Shared::make_mut(object).hidden = true;
        }
        self.document.select(None);
        self.message = "Oculto. Ctrl + H lo vuelve a mostrar todo".into();
    }

    fn show_all(&mut self) {
        if self.document.scene.objects.iter().any(|o| o.hidden) {
            self.document.checkpoint();
            for object in self.document.scene.objects.iter_mut().filter(|o| o.hidden) {
                Shared::make_mut(object).hidden = false;
            }
        }
    }

    /// Muestra u oculta uno.
    fn show(&mut self, id: ObjectId) {
        if self.document.scene.get(id).is_none() {
            return;
        }
        self.document.checkpoint();
        let hide = self.document.scene.get(id).is_some_and(|o| !o.hidden);
        // Con él van los que dependen de él.
        let mut ids = self.document.scene.descendants(&HashSet::from([id]));
        ids.insert(id);
        for object in self.document.scene.objects.iter_mut().filter(|o| ids.contains(&o.id) && o.hidden != hide) {
            Shared::make_mut(object).hidden = hide;
        }
        if hide {
            for id in self.document.selected().intersection(&ids) {
                self.document.toggle(*id);
            }
        }
    }

    // ---------------------------------------------------------- jerarquía

    /// Reúne lo elegido en un grupo nuevo, que queda elegido.
    fn group(&mut self) {
        let Some(ids) = self.some_selected() else { return };
        self.document.checkpoint();
        if let Some(group) = self.document.scene.group(&ids) {
            self.document.select(Some(group));
            self.message = "Agrupado. Al mover el grupo se mueve todo".into();
        } else {
            self.document.rollback();
        }
    }

    /// Cuelga lo elegido de un objeto. Sin decir cuál, del último elegido.
    fn adopt(&mut self, parent: Option<ObjectId>) {
        let Some(mut ids) = self.some_selected() else { return };
        let Some(parent) = parent.or(self.document.selection()) else { return };
        ids.remove(&parent);
        if ids.is_empty() {
            self.message = "Elige los hijos y, al final, con Mayús, al padre".into();
            return;
        }
        self.document.checkpoint();
        // Lo que ya cuelga de otro de los elegidos se queda como está.
        let inside = self.document.scene.descendants(&ids);
        let done = ids.difference(&inside).filter(|&&id| self.document.scene.set_parent(id, Some(parent))).count();
        if done == 0 {
            self.document.rollback();
            self.message = "Un objeto no puede depender de algo que depende de él".into();
            return;
        }
        let name = self.document.scene.get(parent).map(|o| o.name.to_string()).unwrap_or_default();
        self.message = format!("Ahora depende de «{name}»");
    }

    fn release(&mut self) {
        let Some(ids) = self.some_selected() else { return };
        if !self.document.scene.objects.iter().any(|o| ids.contains(&o.id) && o.parent().is_some()) {
            self.message = "No depende de nadie".into();
            return;
        }
        self.document.checkpoint();
        for &id in &ids {
            self.document.scene.set_parent(id, None);
        }
        self.message = "Suelto".into();
    }

    /// Suma a lo elegido todo lo que depende de ello.
    fn select_children(&mut self) {
        let Some(ids) = self.some_selected() else { return };
        let active = self.document.selection();
        let more = self.document.scene.descendants(&ids);
        if more.is_empty() {
            self.message = "No tiene hijos".into();
            return;
        }
        let all: Vec<_> = ids.union(&more).copied().filter(|id| Some(*id) != active).chain(active).collect();
        self.document.select_all(all);
    }

    /// Si no se puede trabajar en el objeto elegido porque no se ve.
    fn is_unseen(&mut self) -> bool {
        let object = self.document.selection().and_then(|id| self.document.scene.get(id));
        let hidden = object.is_some_and(|o| o.hidden);
        if hidden {
            self.message = "El objeto está oculto: muéstralo antes con su ojo".into();
        }
        hidden
    }

    /// El menú de lo que hay bajo el ratón, que pasa a estar elegido.
    fn context_menu(&mut self, at: (i32, i32)) {
        if !self.area.contains(at) || self.box_armed {
            return;
        }
        if self.edit.is_none()
            && !self.is_shaping()
            && let Some(id) = self.pick(at)
            && !self.document.selected().contains(&id)
        {
            self.document.select(Some(id));
        }
        self.shell.open(Menu::Context, at);
    }

    // ---- cambios de vista

    /// Lleva la cámara hasta donde está `self.orbit`, saliendo de `from`.
    fn fly(&mut self, from: [f32; 6], to: [f32; 6]) {
        self.flight = (from != to).then(|| (Instant::now(), from, to));
    }

    /// La vista principal mira de frente a un eje.
    fn look_from(&mut self, (yaw, pitch): panels::Standpoint) {
        self.in_main(|e| {
            let from = e.orbit.values();
            let mut to = from;
            // Por el lado más corto.
            to[4] = yaw + ((from[4] - yaw) / TAU).round() * TAU;
            to[5] = pitch;
            e.orbit.align();
            e.fly(from, to);
        });
    }

    /// Avanza el cambio de vista. Devuelve si sigue.
    fn advance_flight(&mut self) -> bool {
        let Some((start, from, to)) = self.flight else { return false };
        let t = start.elapsed().as_secs_f32() / FLIGHT.as_secs_f32();
        if t >= 1.0 {
            self.flight = None;
            self.orbit.follow(to);
            return false;
        }
        let s = t * t * (3.0 - 2.0 * t);
        self.orbit.follow(std::array::from_fn(|i| from[i] + (to[i] - from[i]) * s));
        true
    }

    /// Centro de la vista activa, en la ventana.
    pub fn view_center(&self) -> (i32, i32) {
        (self.area.x + self.area.w / 2, self.area.y + self.area.h / 2)
    }

    /// Forma que debe tener el puntero.
    pub fn pointer(&self) -> Pointer {
        if self.is_captured() { Pointer::Hidden } else { self.shell.pointer() }
    }

    /// Llamar antes de cambiar la escena desde un control: todo un arrastre
    /// cuenta como un solo paso de historial.
    fn begin_change(&mut self) {
        if !self.editing {
            self.document.checkpoint();
            self.editing = true;
        }
    }

    fn focus(&mut self) {
        let scene = self.display();
        let ids = self.document.selected();
        let bounds = if ids.is_empty() {
            Scene::bounds(&scene.objects)
        } else {
            Scene::bounds(scene.objects.iter().filter(|o| ids.contains(&o.id)))
        };
        self.in_each(|e, _| {
            let from = e.orbit.values();
            e.orbit.focus(bounds);
            let to = e.orbit.values();
            e.orbit.follow(from);
            e.fly(from, to);
        });
    }

    fn add(&mut self, name: &str, mesh: Mesh, smooth: bool, height: f32) {
        self.document.checkpoint();
        let object = self.document.scene.add(name, Arc::new(mesh), smooth);
        object.transform.position.y = height;
        let id = object.id;
        self.document.select(Some(id));
        self.message = format!("{name}: añadido");
    }

    /// Añade los objetos de un archivo OBJ o glTF.
    pub fn import(&mut self, path: &Path) {
        self.finish_modal(false);
        match edilpir_exchange::import(path) {
            Ok(edilpir_exchange::Imported { scene, warnings }) => {
                self.document.checkpoint();
                let own = &mut self.document.scene;
                if scene.is_animated() {
                    // Los fotogramas del archivo solo valen con su velocidad.
                    if !own.is_animated() {
                        own.timeline.fps = scene.timeline.fps;
                    }
                    own.timeline.end = own.timeline.end.max(scene.timeline.end);
                }
                let ids: Vec<ObjectId> = scene.objects.iter().map(|o| own.adopt(o)).collect();
                self.document.set_frame(self.document.frame());
                self.message = match (&warnings[..], ids.len()) {
                    ([], 1) => format!("Importado: {}", scene.objects[0].name),
                    ([], n) => format!("Importados {n} objetos"),
                    ([first, ..], n) => format!("Objetos importados: {n} · Avisos: {} ({first})", warnings.len()),
                };
                self.document.select_all(ids);
                self.focus();
            }
            Err(error) => self.message = error,
        }
    }

    /// Pone una imagen a los objetos seleccionados.
    pub fn set_texture(&mut self, path: &Path, slot: Slot) {
        self.finish_modal(false);
        let ids = self.document.selected();
        if ids.is_empty() {
            self.message = "Selecciona antes el objeto que llevará la imagen".into();
            return;
        }
        match load_texture(path) {
            Ok(texture) => {
                self.message = format!("{}: {}x{}", texture.name, texture.size().0, texture.size().1);
                let mut texture = Arc::new(texture);
                if slot == Slot::Relief {
                    texture = texture.as_relief();
                }
                if slot != Slot::Color && !self.is_live {
                    self.message += ". Se ve en el render (V)";
                }
                self.document.checkpoint();
                let objects = self.document.scene.objects.iter_mut();
                for object in objects.filter(|o| ids.contains(&o.id)).map(Shared::make_mut) {
                    if object.material.pattern != Pattern::Image && object.maps.is_empty() {
                        object.material.mapped = object.base().uvs().is_some();
                    }
                    let (texture, m) = (Some(texture.clone()), &mut object.material);
                    // La imagen multiplica al valor: con 1 se usa tal cual.
                    match slot {
                        Slot::Color => (object.texture, m.pattern) = (texture, Pattern::Image),
                        Slot::Relief => object.maps.relief = texture,
                        Slot::Roughness => (object.maps.roughness, m.roughness) = (texture, 1.0),
                        Slot::Metallic => (object.maps.metallic, m.metallic) = (texture, 1.0),
                    }
                }
            }
            Err(error) => self.message = error,
        }
    }

    fn delete(&mut self) {
        let ids = self.document.selected();
        if !ids.is_empty() {
            self.document.checkpoint();
            let more = &self.document.scene.descendants(&ids) - &ids;
            self.document.scene.objects.retain(|o| !ids.contains(&o.id) && !more.contains(&o.id));
            self.document.select(None);
            self.message = if more.is_empty() { "Borrado".into() } else { "Borrado, con lo que dependía de ello".into() };
        }
    }

    fn duplicate(&mut self) {
        let chosen = self.document.selected();
        if chosen.is_empty() {
            return;
        }
        let mut ids: Vec<ObjectId> = chosen.union(&self.document.scene.descendants(&chosen)).copied().collect();
        ids.sort_unstable();
        self.document.checkpoint();
        let copies: Vec<_> =
            ids.iter().filter_map(|&id| self.document.scene.duplicate(id)).collect();
        // Una pieza copiada junto con el que corta, corta a la copia.
        for &copy in &copies {
            let Some(object) = self.document.scene.get_mut(copy) else { continue };
            if let Some((with, how)) = object.link()
                && let Ok(i) = ids.binary_search(&with)
            {
                object.set_link(Some((copies[i], how)));
            }
            // Y el hijo copiado con su padre pasa a serlo de la copia.
            if let Some(i) = object.parent().and_then(|p| ids.binary_search(&p).ok()) {
                self.document.scene.set_parent(copy, Some(copies[i]));
            }
        }
        // Los hijos van detrás de su padre: se eligen solo los que se habían elegido.
        let new = ids.iter().zip(copies).filter(|(id, _)| chosen.contains(id)).map(|(_, copy)| copy);
        self.document.select_all(new.collect::<Vec<_>>());
        self.start_modal(Tool::Move);
    }

    fn subdivide(&mut self) {
        let ids = self.document.selected();
        let chosen = |o: &&mut Shared| ids.contains(&o.id);
        let mut objects = self.document.scene.objects.clone();
        let count: usize =
            objects.iter_mut().filter(chosen).map(|o| o.base().triangles().len() * 4).sum();
        if ids.is_empty() || count > MAX_SUBDIVIDED {
            if !ids.is_empty() {
                self.message = format!("Demasiados triángulos para subdividir ({count})");
            }
            return;
        }
        // Los objetos que comparten malla la siguen compartiendo.
        let mut done: HashMap<*const Mesh, Arc<Mesh>> = HashMap::new();
        for object in objects.iter_mut().filter(chosen) {
            let fine = done.entry(Arc::as_ptr(object.base()));
            let mesh = fine.or_insert_with(|| Arc::new(object.base().subdivided())).clone();
            let object = Shared::make_mut(object);
            object.smooth = true;
            if let Err(error) = object.set_base(mesh) {
                self.message = error;
                return;
            }
        }
        self.document.checkpoint();
        self.document.scene.objects = objects;
        self.message = format!("Subdividido: {count} triángulos");
    }

    /// Cambia la malla de lo elegido por la que da `make`. Si alguna falla, no cambia ninguna.
    fn rebuild(&mut self, done: &str, make: impl Fn(&Mesh) -> Result<Mesh, String>) {
        let ids = self.document.selected();
        if ids.is_empty() || self.edit.is_some() {
            self.message = if ids.is_empty() { "Elige antes un objeto" } else { "Sal antes de la edición (Tab)" }.into();
            return;
        }
        let start = std::time::Instant::now();
        let mut objects = self.document.scene.objects.clone();
        // Los objetos que comparten malla la siguen compartiendo.
        let mut new: HashMap<*const Mesh, Arc<Mesh>> = HashMap::new();
        let (mut before, mut after) = (0, 0);
        for object in objects.iter_mut().filter(|o| ids.contains(&o.id)) {
            let old = object.base().clone();
            let result = match new.get(&Arc::as_ptr(&old)) {
                Some(mesh) => Ok(mesh.clone()),
                None => make(&old).map(Arc::new),
            };
            let result = result.and_then(|mesh| {
                new.insert(Arc::as_ptr(&old), mesh.clone());
                before += old.triangles().len();
                after += mesh.triangles().len();
                Shared::make_mut(object).set_base(mesh)
            });
            if let Err(error) = result {
                self.message = format!("{}: {error}", object.name);
                return;
            }
        }
        self.document.checkpoint();
        self.document.scene.objects = objects;
        self.message = format!("{done}: de {before} a {after} triángulos en {:.0} ms", start.elapsed().as_secs_f64() * 1e3);
    }

    fn click(&mut self, at: (i32, i32), add: bool) {
        if self.skeleton.is_some() {
            return self.joint_click(at);
        }
        let Some((to_world, _)) = self.edited_transform() else {
            return match self.pick(at) {
                Some(id) if add => self.document.toggle(id),
                None if add => {}
                id => self.document.select(id),
            };
        };
        let view = self.viewpoint(at);
        if let Some(edit) = &mut self.edit {
            match self.double.take() {
                Some(how) => edit.click_loop(how, &view, &to_world, add),
                None => edit.click(&view, &to_world, add),
            }
        }
    }

    /// Selecciona lo que se ve dentro del recuadro entre dos puntos de la ventana.
    fn select_box(&mut self, a: (i32, i32), b: (i32, i32), add: bool) {
        let area = self.area;
        let (w, h) = (area.w.max(0) as usize, area.h.max(0) as usize);
        let columns = (a.0.min(b.0) - area.x).max(0) as usize..((a.0.max(b.0) - area.x + 1).max(0) as usize).min(w);
        let rows = (a.1.min(b.1) - area.y).max(0) as usize..((a.1.max(b.1) - area.y + 1).max(0) as usize).min(h);
        if columns.is_empty() || rows.is_empty() {
            return;
        }
        let camera = self.orbit.camera();
        let mut image = Image::new(w, h);
        let scene = self.display();
        let list = solid(&scene, self.edit.as_ref().map(|e| e.id), &self.pool);
        let Some((to_world, _)) = self.edited_transform() else {
            let options = Options { ids: true, ..Default::default() };
            self.renderer.render(&list, &camera, options, &mut image);
            let mut found = vec![false; list.len() + 1];
            for row in image.pixels().chunks(image.width()).take(rows.end).skip(rows.start) {
                for &id in row.get(columns.clone()).unwrap_or_default() {
                    found[id as usize] = true;
                }
            }
            let hit = (0..list.len()).filter(|&i| found[i + 1]);
            let mut found: Vec<ObjectId> = hit.filter_map(|i| self.owner(&scene, i)).collect();
            found.extend(self.cutters_in(&scene, |x, y| {
                x >= 0.0 && y >= 0.0 && columns.contains(&(x as usize)) && rows.contains(&(y as usize))
            }));
            let before = if add { self.document.selected() } else { HashSet::new() };
            let mut ids: Vec<ObjectId> = before.iter().copied().collect();
            ids.sort_unstable();
            found.sort_unstable();
            found.dedup();
            ids.extend(found.into_iter().filter(|id| !before.contains(id)));
            return self.document.select_all(ids);
        };
        let Some(edit) = &mut self.edit else { return };
        edit.probes(&to_world, &mut self.renderer.overlay);
        self.renderer.render(&list, &camera, Options::default(), &mut image);
        let area = [columns.start, rows.start, columns.end, rows.end].map(|x| x as f32);
        edit.select_seen(&to_world, self.renderer.overlay_seen(), &camera, (w as f32, h as f32), area, add);
    }

    /// De quién es lo que ocupa un sitio en la escena que se ve: el pelo y las partículas,
    /// de su objeto.
    fn owner(&self, scene: &Scene, index: usize) -> Option<ObjectId> {
        let id = scene.objects.get(index)?.id;
        Some(if index < self.document.scene.objects.len() { id } else { id.owner() })
    }

    /// Objeto bajo el ratón.
    fn pick(&mut self, (x, y): (i32, i32)) -> Option<ObjectId> {
        let mut ids = Image::new(self.area.w.max(0) as usize, self.area.h.max(0) as usize);
        let scene = self.display();
        // Las líneas se ven por encima de todo.
        if let Some(id) = self.cutter_at(&scene, (x, y)) {
            return Some(id);
        }
        let options = Options { ids: true, ..Default::default() };
        let pool = &self.pool;
        self.renderer.render(&instances(&scene, &HashSet::new(), pool), &self.orbit.camera(), options, &mut ids);
        // Si la vista ha cambiado de tamaño desde que se pulsó, puede quedar fuera.
        let (x, y) = (usize::try_from(x - self.area.x).ok()?, usize::try_from(y - self.area.y).ok()?);
        let index = *ids.pixels().chunks(ids.width().max(1)).nth(y)?.get(x)? as usize;
        self.owner(&scene, index.checked_sub(1)?)
    }

    // ------------------------------------------------------ transformación

    fn start_modal(&mut self, tool: Tool) {
        self.strip.stop();
        if self.edit.is_some() {
            return self.start_elements(tool, None);
        }
        self.rewind_physics();
        self.document.scene.follow();
        let ids = self.document.selected();
        let scene = &self.document.scene;
        // Los hijos de lo elegido irán detrás de su padre.
        let inside = scene.descendants(&ids);
        let chosen = scene.objects.iter().filter(|o| ids.contains(&o.id) && !inside.contains(&o.id));
        let originals: HashMap<_, _> = chosen.map(|o| (o.id, o.transform)).collect();
        if originals.is_empty() {
            self.message = "Selecciona antes un objeto".into();
            return;
        }
        // En el orden de la escena, para que la suma no dependa de la tabla.
        let sum = scene
            .objects
            .iter()
            .filter_map(|o| originals.get(&o.id))
            .fold(Vec3::ZERO, |s, t| s + t.position);
        let pivot = sum * (1.0 / originals.len() as f32);
        self.document.checkpoint();
        self.modal = Some(Modal {
            tool,
            axis: Axis::Free,
            start: self.input.mouse(),
            pivot,
            typed: Digits::default(),
            held: None,
            done: None,
            target: Target::Objects(originals),
        });
        self.message.clear();
    }

    fn finish_modal(&mut self, keep: bool) {
        self.end_stroke(keep);
        if keep {
            self.apply_modal();
        }
        let Some(modal) = self.modal.take() else { return };
        // Sin cambios no debe quedar un paso vacío en el historial.
        match modal.target {
            Target::Objects(originals) => {
                let same = |o: &Shared| originals.get(&o.id).is_none_or(|t| *t == o.transform);
                if !keep || self.document.scene.objects.iter().all(same) {
                    self.document.rollback();
                }
            }
            Target::Elements(elements) => {
                let moved = self.edit.as_ref().is_some_and(|e| match modal.tool {
                    Tool::Inset | Tool::Bevel => e.mesh != elements.original,
                    _ => e.mesh.positions != elements.base.positions,
                });
                if !keep || !moved {
                    self.document.rollback();
                    self.sync_edit();
                    if let Some(edit) = &mut self.edit {
                        edit.restore(elements.selection);
                    }
                } else if let Some(edit) = &mut self.edit
                    && edit.mesh.has_uvs()
                {
                    // Las paredes de una extrusión no tenían área al crearse.
                    let mut mesh = edit.mesh.clone();
                    mesh.unfold_flat();
                    let id = edit.id;
                    if mesh.uvs != edit.mesh.uvs
                        && let Ok(mesh) = edit.replace(mesh)
                    {
                        self.set_object_mesh(id, mesh);
                    }
                }
            }
        }
    }

    fn apply_modal(&mut self) {
        let Some(mut modal) = self.modal.take() else { return };
        if let Some(motion) = self.motion(&modal) {
            let reach = modal.reach().unwrap_or(0.0);
            match &modal.target {
                Target::Objects(all) => self.apply_to_objects(all, modal.pivot, motion),
                Target::Elements(elements) if modal.done != Some((motion, self.segments, reach)) => {
                    modal.done = Some((motion, self.segments, reach));
                    self.apply_to_elements(modal.tool, modal.pivot, elements, motion);
                }
                Target::Elements(_) => {}
            }
        }
        self.modal = Some(modal);
    }

    fn motion(&self, modal: &Modal) -> Option<Motion> {
        let (axis, direction) = match modal.axis {
            Axis::World(i) => (i as u32, Vec3::ZERO),
            Axis::Free => (3, Vec3::ZERO),
            Axis::Along(d) => (4, d),
        };
        let inside = |(x, y): (i32, i32)| [(x - self.area.x) as f32, (y - self.area.y) as f32];
        let typed = modal.typed.parse();
        let drag = Drag {
            tool: modal.tool,
            axis,
            direction: direction.to_array(),
            pivot: modal.pivot.to_array(),
            camera: native(&self.orbit.camera()),
            size: [self.area.w as f32, self.area.h as f32],
            start: inside(modal.start),
            now: inside(self.input.mouse()),
            typed: typed.as_ref().copied().unwrap_or(0.0),
            has_typed: typed.is_ok(),
        };
        let mut motion = drag.motion()?;
        if self.magnet != self.ctrl && !drag.has_typed {
            exact(&mut motion, axis == 4);
        }
        Some(motion)
    }

    fn apply_to_objects(
        &mut self,
        originals: &HashMap<ObjectId, Transform>,
        pivot: Vec3,
        motion: Motion,
    ) {
        let moved = |t: &Transform| motion.object(pivot.to_array(), &t.to_values()).map(Transform::from_values);
        // Si alguno no puede, no se mueve ninguno.
        let new: Option<HashMap<ObjectId, Transform>> =
            originals.iter().map(|(&id, t)| Some((id, moved(t)?))).collect();
        let Some(new) = new else { return };
        let frame = self.now();
        let scene = &mut self.document.scene;
        for (id, t) in new {
            if scene.get(id).is_none_or(|o| o.transform == t) {
                continue;
            }
            // Va a dibujarse de nuevo: guardar lo de antes obligaría a copiar
            // la lista entera de objetos.
            self.shown = None;
            self.panes.forget();
            if let Some(object) = scene.get_mut(id) {
                object.place(t, frame);
            }
        }
    }

    // -------------------------------------------------------- modo edición

    /// Mantiene el modo edición acorde con el documento.
    fn sync_edit(&mut self) {
        let Some(edit) = &mut self.edit else { return };
        match self.document.scene.get(edit.id) {
            Some(object) if self.document.selection() == Some(edit.id) => edit.sync(object.base()),
            _ => self.edit = None,
        }
        if self.edit.is_none() {
            self.knife = None;
        }
    }

    /// Mantiene los modos acordes con el documento.
    fn sync_modes(&mut self) {
        self.document.scene.follow();
        self.sync_edit();
        self.sync_sculpt();
        self.sync_skeleton();
        self.sync_comb();
        self.sync_curve();
        // La malla se edita en reposo.
        let edited = self.edit.as_ref().map(|e| e.id).or(self.sculpt.as_ref().map(|s| s.id()));
        let edited = edited.or(self.combing.as_ref().map(|c| c.id()));
        self.document.rest(edited.or(self.skeleton.as_ref().and_then(|s| s.resting())));
    }

    /// Si un clic en la vista hace algo distinto de elegir objetos o elementos.
    fn is_shaping(&self) -> bool {
        self.sculpt.is_some() || self.skeleton.is_some() || self.combing.is_some()
    }

    fn toggle_edit(&mut self) {
        self.end_stroke(true);
        (self.sculpt, self.skeleton, self.combing) = (None, None, None);
        if self.edit.take().is_some() || self.is_unseen() {
            return;
        }
        let Some((id, base)) = self.chosen_mesh() else { return };
        match EditState::new(id, &base) {
            Ok(edit) => self.edit = Some(edit),
            Err(error) => self.message = error,
        }
    }

    fn set_object_mesh(&mut self, id: ObjectId, mesh: Arc<Mesh>) {
        if let Some(object) = self.document.scene.get_mut(id)
            && let Err(error) = object.set_base(mesh)
        {
            self.message = error;
        }
    }

    fn edited_transform(&self) -> Option<(Affine, Affine)> {
        let object = self.document.scene.get(self.edit.as_ref()?.id)?;
        let to_world = object.transform.matrix();
        Some((to_world, to_world.inverse()?))
    }

    /// Transforma la selección. `extruded` es la malla de partida si no es la
    /// actual, con el eje por el que se mueve.
    fn start_elements(&mut self, tool: Tool, extruded: Option<(EditMesh, Selection, Axis)>) {
        self.strip.stop();
        let Some((to_world, to_local)) = self.edited_transform() else { return };
        let Some(edit) = &self.edit else { return };
        let enough = match tool {
            Tool::Inset => !edit.faces().is_empty(),
            Tool::Bevel => !edit.edges().is_empty(),
            _ => !edit.is_empty(),
        };
        if !enough {
            self.message = match tool {
                Tool::Inset => "Selecciona antes alguna cara",
                Tool::Bevel => "Selecciona antes alguna arista",
                _ => "Selecciona antes algo",
            }
            .into();
            return;
        }
        let pulls = self.pull.on && extruded.is_none() && !matches!(tool, Tool::Inset | Tool::Bevel);
        let original = edit.mesh.clone();
        let selection = edit.selection.clone();
        self.segments = self.segments.min(max_segments(edit.edges().len()));
        self.document.checkpoint();
        let mut axis = Axis::Free;
        if let Some((mesh, selection, along)) = extruded {
            axis = along;
            let id = edit.id;
            let edit = self.edit.as_mut().unwrap();
            match edit.replace(mesh) {
                Ok(mesh) => {
                    edit.restore(selection);
                    self.set_object_mesh(id, mesh);
                }
                Err(error) => {
                    self.message = error;
                    return self.document.rollback();
                }
            }
        }
        let edit = self.edit.as_ref().unwrap();
        let vertices = edit.vertices().to_vec();
        let pivot = middle(edit, &to_world).unwrap_or_default();
        if pulls && self.pull.radius <= 0.0 {
            // Para empezar, una parte de lo que mide el objeto.
            let size = edit.mesh.positions.iter().map(|&p| (to_world.point(p) - pivot).length()).fold(0.0, f32::max);
            self.pull.radius = (size * 0.4).clamp(MIN_REACH, MAX_REACH);
        }
        let pull = pulls.then(|| Pulled::new(edit, &edit.mesh, &to_world, &vertices, self.pull.radius));
        self.modal = Some(Modal {
            tool,
            axis,
            start: self.input.mouse(),
            pivot,
            typed: Digits::default(),
            held: None,
            done: None,
            target: Target::Elements(Box::new(Elements {
                original,
                selection,
                base: edit.mesh.clone(),
                faces: edit.faces().to_vec(),
                edges: edit.edges(),
                pull,
                vertices,
                to_world,
                to_local,
            })),
        });
        self.message.clear();
    }

    fn apply_to_elements(&mut self, tool: Tool, pivot: Vec3, e: &Elements, motion: Motion) {
        let Some(edit) = &mut self.edit else { return };
        let result = if motion.kind == MotionKind::Amount {
            let amount = motion.amount / e.to_world.determinant().abs().cbrt();
            let mut mesh = e.base.clone();
            if amount == 0.0 {
                edit.replace(mesh).inspect(|_| edit.restore(e.selection.clone()))
            } else if tool == Tool::Inset && edit.mesh.faces.len() > mesh.faces.len() && !mesh.has_uvs() {
                // Las caras ya están: solo cambia dónde quedan sus vértices.
                let first = mesh.positions.len() as u32;
                edit.place((first..).zip(mesh.inset_points(&e.faces, amount)))
            } else if tool == Tool::Inset {
                mesh.inset(&e.faces, amount);
                edit.replace(mesh).inspect(|_| edit.select_faces(&e.faces))
            } else {
                match mesh.bevel(&e.edges, amount, self.segments) {
                    Ok(first) => {
                        let new: Vec<usize> = (first..mesh.faces.len()).collect();
                        edit.replace(mesh).inspect(|_| edit.select_faces(&new))
                    }
                    Err(error) => Err(error),
                }
            }
        } else {
            let frames = [&e.to_world.columns(), &e.to_local.columns()];
            let from = Vec3::arrays(&e.base.positions);
            let (list, weights) = match &e.pull {
                Some(p) => (&p.vertices, Some(&p.weights[..])),
                None => (&e.vertices, None),
            };
            let moved = edit.shift(|to| {
                if weights.is_some() {
                    // Al encoger la influencia, lo que queda fuera vuelve a su sitio.
                    to.copy_from_slice(from);
                }
                motion.points(pivot.to_array(), frames, from, list, weights, to)
            });
            let Some(mesh) = moved else { return };
            mesh
        };
        let id = edit.id;
        match result {
            Ok(mesh) => self.set_object_mesh(id, mesh),
            Err(error) => self.message = error,
        }
    }

    fn change_segments(&mut self, steps: f32) {
        let Some(Modal { target: Target::Elements(e), .. }) = &self.modal else { return };
        let wanted = self.segments.saturating_add_signed(steps.signum() as isize);
        self.segments = wanted.clamp(1, max_segments(e.edges.len()));
        self.apply_modal();
    }

    fn change_reach(&mut self, steps: f32) {
        let (Some(Modal { target: Target::Elements(e), .. }), Some(edit)) = (&mut self.modal, &self.edit) else { return };
        self.pull.radius = (self.pull.radius * 1.15f32.powf(steps)).clamp(MIN_REACH, MAX_REACH);
        e.pull = Some(Pulled::new(edit, &e.base, &e.to_world, &e.vertices, self.pull.radius));
        self.apply_modal();
    }

    fn extrude(&mut self) {
        let Some((_, to_local)) = self.edited_transform() else { return };
        let Some(edit) = &self.edit else { return };
        let mut mesh = edit.mesh.clone();
        let faces = edit.faces().to_vec();
        let (selection, axis) = if !faces.is_empty() {
            let sum = faces.iter().fold(Vec3::ZERO, |s, &f| s + mesh.normal(f));
            // La normal va al mundo con la traspuesta de la inversa.
            let normal = vec3(to_local.x.dot(sum), to_local.y.dot(sum), to_local.z.dot(sum));
            mesh.extrude_faces(&faces);
            let normal = normal.normalized();
            let axis = if normal == Vec3::ZERO { Axis::Free } else { Axis::Along(normal) };
            (Selection::of_faces(edit.mode, &mesh, &faces), axis)
        } else {
            match mesh.extrude_edges(&edit.edges()) {
                Ok(edges) if !edges.is_empty() => {
                    (Selection::of_edges(edit.mode, &edges), Axis::Free)
                }
                Ok(_) => {
                    self.message = "Selecciona antes caras o aristas del borde".into();
                    return;
                }
                Err(error) => {
                    self.message = error;
                    return;
                }
            }
        };
        self.start_elements(Tool::Move, Some((mesh, selection, axis)));
    }

    /// Operación inmediata. Si falla, no cambia nada ni deja paso de historial.
    fn edit_mesh(
        &mut self,
        operation: impl FnOnce(&EditState, &mut EditMesh) -> Result<After, String>,
    ) {
        let Some(edit) = &mut self.edit else { return };
        let mut mesh = edit.mesh.clone();
        let result = operation(edit, &mut mesh).and_then(|after| {
            let selection = edit.selection.clone();
            edit.selection = Selection::default();
            match edit.replace(mesh) {
                Ok(mesh) => Ok((after, mesh, selection)),
                Err(error) => {
                    edit.restore(selection);
                    Err(error)
                }
            }
        });
        match result {
            Ok((after, mesh, selection)) => {
                match after {
                    After::Nothing => {}
                    After::Same => edit.restore(selection),
                    After::Vertex(v) => edit.select_vertex(v),
                    After::Edges(edges) => edit.select_edges(&edges),
                    After::Face(f) => edit.select_faces(&[f]),
                    After::Faces(list) => edit.select_faces(&list),
                }
                let id = edit.id;
                self.document.checkpoint();
                self.set_object_mesh(id, mesh);
                self.message.clear();
            }
            Err(error) => self.message = error,
        }
    }

    fn loop_cut(&mut self) {
        self.edit_mesh(|edit, mesh| match edit.edges()[..] {
            [e] => mesh.loop_cut(e).map(After::Edges),
            _ => Err("Selecciona una sola arista para el corte en bucle".into()),
        });
    }

    fn fill(&mut self) {
        let eye = self.orbit.camera().eye;
        let Some((_, to_local)) = self.edited_transform() else { return };
        self.edit_mesh(|edit, mesh| {
            mesh.fill(edit.vertices(), to_local.point(eye)).map(After::Face)
        });
    }

    fn merge(&mut self) {
        self.edit_mesh(|edit, mesh| match edit.vertices() {
            list if list.len() < 2 => Err("Selecciona al menos dos vértices".into()),
            list => Ok(After::Vertex(mesh.merge(list))),
        });
    }

    /// Une con caras los dos bordes elegidos, o los de las caras elegidas.
    fn bridge(&mut self) {
        self.edit_mesh(|edit, mesh| {
            let first = match edit.mode {
                Mode::Face => mesh.bridge(edit.faces(), &[]),
                _ => mesh.bridge(&[], &edit.edges()),
            }?;
            Ok(After::Faces((first..mesh.faces.len()).collect()))
        });
    }

    fn spread(&mut self, how: Spread) {
        let Some(edit) = &mut self.edit else { return };
        self.message = match edit.spread(how) {
            true => String::new(),
            false => "Elige antes una arista, dos vértices seguidos o una cara".into(),
        };
    }

    /// Reparte mejor los vértices elegidos, o todos.
    fn relax(&mut self) {
        self.edit_mesh(|edit, mesh| {
            mesh.positions = edit.relaxed(5);
            Ok(After::Same)
        });
    }

    /// Da la vuelta a las caras elegidas, o pone todas hacia fuera.
    fn flip(&mut self, outward: bool) {
        let mut turned = None;
        self.edit_mesh(|edit, mesh| {
            if outward {
                let count = mesh.orient();
                turned = Some(count);
                return if count > 0 { Ok(After::Same) } else { Err("Todas las caras miraban ya hacia fuera".into()) };
            }
            mesh.flip(edit.faces_or_all());
            Ok(After::Same)
        });
        if let Some(count @ 1..) = turned {
            self.message = format!("{count} caras giradas");
        }
    }

    /// Las caras elegidas pasan a ser otro objeto, igual en todo lo demás.
    fn separate(&mut self) {
        let Some(edit) = &self.edit else { return };
        let (id, count) = (edit.id, edit.mesh.faces.len() as u32);
        let chosen: HashSet<u32> = edit.faces().iter().map(|&f| f as u32).collect();
        if chosen.is_empty() || chosen.len() == count as usize {
            self.message = "Elige algunas caras, pero no todas".into();
            return;
        }
        let rest = (0..count).filter(|f| !chosen.contains(f)).collect();
        let without = |gone: &HashSet<u32>| {
            let mut mesh = edit.mesh.clone();
            mesh.delete_faces(gone);
            mesh.to_mesh().map(Arc::new)
        };
        let (part, left) = match (without(&rest), without(&chosen)) {
            (Ok(part), Ok(left)) => (part, left),
            (Err(error), _) | (_, Err(error)) => {
                self.message = error;
                return;
            }
        };
        self.document.checkpoint();
        let Some(copy) = self.document.scene.duplicate(id) else { return self.document.rollback() };
        self.message.clear();
        self.set_object_mesh(copy, part);
        self.set_object_mesh(id, left);
        self.sync_edit();
        if let Some(edit) = &mut self.edit {
            edit.restore(Selection::default());
        }
        if self.message.is_empty() {
            let name = self.document.scene.get(copy).map_or(String::new(), |o| o.name.to_string());
            self.message = format!("{name}: {} caras", chosen.len());
        }
    }

    /// Deja caer cada objeto elegido, con sus hijos, sobre lo que tenga debajo o el suelo.
    fn drop_down(&mut self) {
        let chosen = self.document.selected();
        if chosen.is_empty() || self.edit.is_some() {
            self.message = "Selecciona antes un objeto".into();
            return;
        }
        let under = self.document.scene.descendants(&chosen);
        let box_of = |o: &Shared| {
            let to_world = o.transform.matrix();
            o.mesh.bounds().map(|(lo, hi)| {
                let corner = |i: u32| {
                    let pick = |bit: u32, a: f32, b: f32| if i >> bit & 1 == 0 { a } else { b };
                    to_world.point(vec3(pick(0, lo.x, hi.x), pick(1, lo.y, hi.y), pick(2, lo.z, hi.z)))
                };
                (1..8).map(corner).fold((corner(0), corner(0)), |(a, b), p| (a.min(p), b.max(p)))
            })
        };
        // De abajo arriba, para que una pila caiga en orden.
        let mut list: Vec<(f32, ObjectId)> = (self.document.scene.objects.iter())
            .filter(|o| chosen.contains(&o.id) && !under.contains(&o.id))
            .filter_map(|o| Some((box_of(o)?.0.y, o.id)))
            .collect();
        list.sort_by(|a, b| a.0.total_cmp(&b.0));
        self.document.checkpoint();
        let frame = self.now();
        let mut count = 0;
        for (_, id) in list {
            let scene = &mut self.document.scene;
            let mut own = scene.descendants(&HashSet::from([id]));
            own.insert(id);
            let boxes: Vec<_> = scene.objects.iter().map(|o| box_of(o).filter(|_| !o.hidden)).collect();
            let whole = (scene.objects.iter().zip(&boxes).filter(|(o, _)| own.contains(&o.id)))
                .filter_map(|(_, b)| *b)
                .reduce(|(a, b), (c, d)| (a.min(c), b.max(d)));
            let Some((low, high)) = whole else { continue };
            let meets = |(a, b): (Vec3, Vec3)| a.x <= high.x && b.x >= low.x && a.z <= high.z && b.z >= low.z && a.y <= high.y;
            let pieces = |mine: bool| -> Vec<Piece> {
                (scene.objects.iter().zip(&boxes))
                    .filter(|(o, b)| own.contains(&o.id) == mine && b.is_some_and(|b| mine || meets(b)))
                    .map(|(o, _)| piece(&o.mesh, &o.transform.matrix()))
                    .collect()
            };
            let gap = edilpir_kernels::reach::drop(&pieces(true), &pieces(false));
            if !gap.is_finite() || gap.abs() < (high.y - low.y).max(1e-3) * 1e-5 {
                continue;
            }
            if let Some(object) = scene.get_mut(id) {
                let mut t = object.transform;
                t.position.y -= gap;
                object.place(t, frame);
                count += 1;
            }
            scene.follow();
        }
        if count == 0 {
            self.document.rollback();
        }
        self.message = match count {
            0 => "Ya estaba apoyado".into(),
            1 => "Apoyado".into(),
            n => format!("{n} objetos apoyados"),
        };
    }

    /// Ciñe los objetos elegidos a la superficie del último, como una funda.
    fn fit_onto(&mut self) {
        let ids = self.document.selected();
        let target = self.document.selection().filter(|_| ids.len() > 1 && self.edit.is_none());
        let Some(target) = target.and_then(|id| self.document.scene.objects.iter().find(|o| o.id == id)).cloned() else {
            self.message = "Elige lo que se ciñe y, el último, sobre qué".into();
            return;
        };
        let place = target.transform.matrix();
        let surface = piece(&target.mesh, &place);
        // Pegado del todo, las dos superficies se confundirían.
        let size = target.mesh.bounds().map_or(0.0, |(lo, hi)| (hi - lo).length() * place.determinant().abs().cbrt());
        let mut new = Vec::new();
        for object in self.document.scene.objects.iter().filter(|o| ids.contains(&o.id) && o.id != target.id) {
            let to_world = object.transform.matrix();
            let Some(back) = to_world.inverse() else { continue };
            let base = object.base();
            let points = edilpir_kernels::reach::fit(&piece(base, &to_world), &back.columns(), &surface, size * 0.003);
            match points.map(|p| base.with_positions(Vec3::list(&p))) {
                Some(Ok(mesh)) => new.push((object.id, Arc::new(mesh))),
                Some(Err(error)) => self.message = error,
                None => self.message = format!("{}: no tiene superficie", target.name),
            }
        }
        if new.is_empty() {
            return;
        }
        self.document.checkpoint();
        self.message = format!("Ceñido a {}", target.name);
        for (id, mesh) in new {
            self.set_object_mesh(id, mesh);
        }
    }

    fn delete_elements(&mut self) {
        self.edit_mesh(|edit, mesh| {
            let doomed: HashSet<u32> = match edit.mode {
                Mode::Face => edit.faces().iter().map(|&f| f as u32).collect(),
                Mode::Vertex => {
                    let gone: HashSet<u32> = edit.vertices().iter().copied().collect();
                    touching(mesh, |face| face.iter().any(|v| gone.contains(v)))
                }
                Mode::Edge => {
                    let gone: HashSet<_> = edit.edges().into_iter().collect();
                    touching(mesh, |face| {
                        let next = face.iter().cycle().skip(1);
                        face.iter().zip(next).any(|(&a, &b)| gone.contains(&edge(a, b)))
                    })
                }
            };
            if doomed.is_empty() {
                return Err("No hay nada que borrar".into());
            }
            mesh.delete_faces(&doomed);
            Ok(After::Nothing)
        });
    }

    fn edit_key(&mut self, key: Key) -> bool {
        let Some(edit) = &mut self.edit else { return false };
        match key {
            Key::Tab => self.toggle_edit(),
            Key::Char('1') => edit.set_mode(Mode::Vertex),
            Key::Char('2') => edit.set_mode(Mode::Edge),
            Key::Char('3') => edit.set_mode(Mode::Face),
            Key::Char('A') => edit.toggle_all(),
            Key::Char('E') => self.extrude(),
            Key::Char('I') => self.start_elements(Tool::Inset, None),
            Key::Char('B') => self.start_elements(Tool::Bevel, None),
            Key::Char('K') => self.loop_cut(),
            Key::Char('L') => self.start_knife(),
            Key::Char('F') => self.fill(),
            Key::Char('M') => self.merge(),
            Key::Char('J') => self.bridge(),
            Key::Char('O') => self.pull.on = !self.pull.on,
            Key::Char('T') => self.relax(),
            Key::Char('P') => self.separate(),
            Key::Char('X') | Key::Delete => self.delete_elements(),
            Key::Escape => edit.restore(Selection::default()),
            // Son acciones sobre objetos completos.
            Key::Char('D') => {}
            _ => return false,
        }
        true
    }

    // ------------------------------------------------------------ cuchillo

    fn start_knife(&mut self) {
        self.knife = Some(Knife { start: None, through: self.knife_through });
        self.message.clear();
    }

    fn viewpoint(&self, at: (i32, i32)) -> Viewpoint {
        Viewpoint {
            camera: self.orbit.camera(),
            size: (self.area.w as f32, self.area.h as f32),
            mouse: ((at.0 - self.area.x) as f32, (at.1 - self.area.y) as f32),
        }
    }

    /// Fija un extremo del corte, ajustado al vértice más cercano; con los dos,
    /// corta.
    fn knife_point(&mut self, at: (i32, i32)) {
        let Some((to_world, _)) = self.edited_transform() else { return };
        let view = self.viewpoint(at);
        let (Some(knife), Some(edit)) = (&mut self.knife, &self.edit) else { return };
        let point = edit.snap(&view, &to_world);
        match knife.start {
            None => knife.start = Some(point),
            Some(start) => {
                let through = knife.through;
                self.knife = None;
                self.cut(start, point, through, &to_world);
            }
        }
    }

    fn cut(&mut self, a: (f32, f32), b: (f32, f32), through: bool, to_world: &Affine) {
        let length = (b.0 - a.0).hypot(b.1 - a.1);
        if length < 2.0 {
            self.message = "Los dos puntos del corte están demasiado juntos".into();
            return;
        }
        let camera = self.orbit.camera();
        let (w, h) = (self.area.w as f32, self.area.h as f32);
        let unit = 2.0 * camera.tan_half_fov / h;
        let ray = |(x, y): (f32, f32)| {
            camera.forward + camera.right * ((x - w * 0.5) * unit) - camera.up * ((y - h * 0.5) * unit)
        };
        let normal = ray(a).cross(ray(b)).normalized();
        let Some(edit) = &self.edit else { return };
        let crossings = edit.mesh.crossings(|p| {
            let d = to_world.point(p) - camera.eye;
            let side = d.dot(normal);
            // A menos de medio píxel de la línea, el vértice está en ella.
            if side.abs() < 0.5 * unit * d.dot(camera.forward).abs() { 0.0 } else { side }
        });
        // Solo entre los dos extremos, con un píxel de margen.
        let direction = ((b.0 - a.0) / length, (b.1 - a.1) / length);
        let mut accepted: Vec<bool> = crossings
            .iter()
            .map(|c| {
                project(&camera, to_world.point(c.point), w, h).is_some_and(|(x, y)| {
                    let along = (x - a.0) * direction.0 + (y - a.1) * direction.1;
                    (-1.0..=length + 1.0).contains(&along)
                })
            })
            .collect();
        if !through {
            let seen = {
                let mark = |c: &Crossing| Mark::point(to_world.point(c.point), 0, 3);
                self.renderer.overlay = crossings.iter().map(mark).collect();
                let mut image = Image::new(self.area.w as usize, self.area.h as usize);
                let list = solid(&self.document.scene, self.edit.as_ref().map(|e| e.id), &self.pool);
                self.renderer.render(&list, &camera, Options::default(), &mut image);
                self.renderer.overlay_seen()
            };
            accepted.iter_mut().zip(seen).for_each(|(a, seen)| *a &= seen);
        }
        self.edit_mesh(|_, mesh| match mesh.cut(&crossings, &accepted) {
            lines if lines.is_empty() => Err("El corte debe cruzar alguna cara de lado a lado".into()),
            lines => Ok(After::Edges(lines)),
        });
    }

    // -------------------------------------------------------------- dibujo

    /// Dibuja la ventana completa. Devuelve la imagen, si hace falta otro
    /// fotograma y lo que haya pedido la interfaz.
    pub fn draw(&mut self, width: usize, height: usize, scale: f32) -> (&[u32], bool, Option<Request>) {
        let old_taste = self.taste;
        let scale = scale * self.taste.size as f32 / 100.0;
        let px = |v: f32| (v * scale).round() as i32;
        if self.font.height != px(17.0) as usize {
            self.font = rasterize_font(px(17.0) as usize);
        }
        self.poll_code();
        if self.game.is_some() {
            let again = self.draw_game(width, height);
            return (&self.frame, again, None);
        }
        let (w, h) = (width as i32, height as i32);
        let (top, bottom, gap) = (px(34.0), px(26.0), px(4.0));
        // Las barras son tarjetas con un hueco entre ellas; `left` y `right` lo incluyen.
        let left = px(42.0) + gap * 2;
        let right = ((self.side.width * px(17.0) as f32).round() as i32 + gap * 2).clamp(0, (w - left).max(0));
        let strip = if self.code.open {
            code::height(self.font.height, px(4.0)).min((h - top - bottom) * 3 / 5).max(0)
        } else if self.strip.open {
            timeline::height(&self.font, px(4.0), self.strip.panel.graph.open, self.chosen_clip().is_some(), &self.document.scene.timeline)
        } else if self.graph.open {
            nodes::height(&self.font, px(4.0)).min((h - top - bottom) * 2 / 3).max(0)
        } else {
            0
        };
        let shelf = if self.shelf.open { shelf::height(self.font.height, gap).min((h - top - bottom - strip) / 2).max(0) } else { 0 };
        // Con su hueco encima.
        let below = |size: i32| if size > 0 { size + gap } else { 0 };
        let wide = (w - left - right).max(0);
        self.lay_out(Rect::new(left, top, wide, (h - top - bottom - below(strip) - below(shelf)).max(0)));
        self.sync_modes();
        let exporting = self.advance_sequence();
        let playing = self.advance_playback();
        let mut flying = false;
        self.in_each(|e, _| flying |= e.advance_flight());
        self.apply_modal();
        self.apply_stroke();
        self.move_joint();
        self.move_knot();
        self.paint_on();
        self.comb_on();

        let scene = self.display();
        if self.edit.is_none() {
            // En orden, para que la suma no dependa de la tabla.
            let mut ids: Vec<ObjectId> = self.document.selected().into_iter().collect();
            ids.sort_unstable();
            let chosen = ids.iter().filter_map(|&id| scene.get(id));
            let (sum, n) = chosen.fold((Vec3::ZERO, 0), |(s, n), o| (s + o.transform.position, n + 1));
            self.pivot = (n > 0).then(|| sum * (1.0 / n as f32));
        }
        self.frame.clear();
        self.frame.resize(width * height, edilpir_ui::window());
        let (mut again, mut elapsed) = (false, 0.0);
        self.in_each(|e, _| {
            let (more, time) = e.draw_view(&scene, exporting);
            again |= more;
            elapsed += time;
            let (r, vw) = (e.area, e.area.w as usize);
            if !e.panes.is_side() {
                e.mount();
            }
            let view = if e.is_mounted && !e.panes.is_side() { &e.mounted } else { &e.view };
            for (y, row) in view.pixels().chunks(vw.max(1)).enumerate() {
                let to = (r.y as usize + y) * width + r.x as usize;
                e.frame[to..to + vw].copy_from_slice(row);
            }
        });

        let before = self.document.scene.clone();
        let clicked = self.input.pressed || self.input.released;
        let mut frame = std::mem::take(&mut self.frame);
        let mut input = self.input.clone();
        let font = std::mem::take(&mut self.font);
        let canvas = Canvas::new(&mut frame, width, height);
        let mut ui = Ui::new(canvas, &font, &mut input);
        let radius = px(7.0);
        self.shell.begin();
        self.in_each(|e, active| e.draw_over(&mut ui, &scene, active));
        self.draw_borders(&mut ui);
        let mut request = self.top_bar(&mut ui, Rect::new(0, 0, w, top), gap);
        // Un menú abierto se queda con el ratón: lo de debajo no lo ve.
        let covered = self.shell.is_open().then_some((ui.input.mouse, ui.input.pressed));
        if covered.is_some() {
            (ui.input.mouse, ui.input.pressed) = ([i32::MIN / 2; 2], false);
        }
        let tools = Rect::new(gap, top, left - gap * 2, h - top - bottom);
        self.tool_bar(&mut ui, tools, gap);
        if strip > 0 {
            let r = Rect::new(left, h - bottom - below(shelf) - strip, wide, strip);
            if self.code.open {
                request = request.or(self.draw_code(&mut ui, r, gap));
            } else if self.strip.open {
                request = request.or(self.timeline(&mut ui, r, gap));
            } else {
                self.draw_nodes(&mut ui, r, gap);
            }
            ui.canvas.mask(r, radius);
        }
        if shelf > 0 {
            let r = Rect::new(left, h - bottom - shelf, wide, shelf);
            let (more, asked) = self.draw_shelf(&mut ui, r, gap);
            again |= more;
            request = request.or(asked);
            ui.canvas.mask(r, radius);
        }
        let side = Rect::new(w - right + gap, top, (right - gap * 2).max(0), h - top - bottom);
        request = request.or(self.side_panel(&mut ui, side, gap));
        for r in [tools, side, self.panes.whole] {
            ui.canvas.mask(r, radius);
        }
        self.status_bar(&mut ui, Rect::new(0, h - bottom, w, bottom), gap, elapsed);
        if let Some(covered) = covered {
            (ui.input.mouse, ui.input.pressed) = covered;
        }
        self.draw_ghost(&mut ui);
        let (more, asked) = self.popups(&mut ui, gap);
        again |= more;
        request = request.or(asked);
        self.frame = frame;
        self.font = font;
        input.end_frame();
        if !input.is_dragging() {
            self.editing = false;
        }
        self.input = input;
        again |= self.drop_item();
        self.keep_taste(old_taste);
        self.keep_safe();
        again |= old_taste != self.taste;
        again |= playing || flying || exporting || clicked || before != self.document.scene;
        (&self.frame, again, request)
    }

    /// Lo que va encima de la imagen de una vista.
    fn draw_over(&mut self, ui: &mut Ui, scene: &Scene, active: bool) {
        let camera = self.orbit.camera();
        if let Some(Modal { axis, pivot, .. }) = self.modal
            && let Some(direction) = axis.direction()
        {
            let color = if let Axis::World(i) = axis { AXIS_COLORS[i] } else { TEXT };
            self.draw_axis(ui, &camera, pivot, direction, color);
        }
        self.draw_cutters(ui, scene);
        self.draw_skeleton(ui);
        self.draw_curve(ui);
        self.draw_pins(ui, &camera, scene);
        self.view_overlay(ui, active);
        if !active {
            return;
        }
        if let Some(Press { boxing: true, dragging: true, start, .. }) = self.press {
            let r = self.area;
            let inside = |(x, y): (i32, i32)| {
                let x = x.clamp(r.x, (r.x + r.w - 1).max(r.x));
                (x as f32, y.clamp(r.y, (r.y + r.h - 1).max(r.y)) as f32)
            };
            let (a, b) = (inside(start), inside(self.input.mouse()));
            for (from, to) in [
                (a, (b.0, a.1)),
                ((b.0, a.1), b),
                (b, (a.0, b.1)),
                ((a.0, b.1), a),
            ] {
                ui.canvas.line_in(self.area, from, to, TEXT);
            }
        }
        if let Some(Knife { start: Some(start), .. }) = self.knife {
            let (x, y) = (self.area.x as f32, self.area.y as f32);
            let mouse = (self.input.mouse().0 as f32, self.input.mouse().1 as f32);
            ui.canvas.line_in(self.area, (start.0 + x, start.1 + y), mouse, 0xFFFFFF);
        }
        let (x, y) = (self.input.mouse().0 as f32, self.input.mouse().1 as f32);
        if let Some(radius) = self.brush_radius() {
            circle(ui, self.area, (x, y), radius);
        }
        // Hasta dónde llega la influencia, alrededor de lo que se mueve.
        if let Some(modal) = &self.modal
            && let Some(reach) = modal.reach()
        {
            let (w, h) = (self.area.w as f32, self.area.h as f32);
            let depth = (modal.pivot - camera.eye).dot(camera.forward);
            if let Some((x, y)) = project(&camera, modal.pivot, w, h) {
                let center = (x + self.area.x as f32, y + self.area.y as f32);
                circle(ui, self.area, center, reach * h / (2.0 * camera.tan_half_fov * depth));
            }
        }
    }

    /// Pone el montaje encima de la vista principal, sin cambiarla.
    fn mount(&mut self) {
        self.is_mounted = self.shows_montage() && self.sequence.is_none();
        if !self.is_mounted {
            return;
        }
        let size = (self.view.width(), self.view.height());
        self.mounted.resize(size.0, size.1);
        self.mounted.pixels_mut().copy_from_slice(self.view.pixels());
        let stage = crate::montage::Stage::within(size, self.strip.size());
        let frame = self.now();
        self.montage.draw(&self.document.scene.timeline, frame, stage, &self.pool, &mut self.mounted);
        if let Some(problem) = self.montage.problem() {
            self.message = problem.to_owned();
        }
    }

    /// Pone al día la imagen de la vista activa. Devuelve si le queda trabajo y lo que
    /// se tardó en dibujar lo que enseña.
    fn draw_view(&mut self, scene: &Scene, exporting: bool) -> (bool, f32) {
        let start = Instant::now();
        let mut again = false;
        let (vw, vh) = (self.area.w as usize, self.area.h as usize);
        let camera = self.orbit.camera();
        let working = self.edit.is_some() || self.is_shaping();
        let main = !self.panes.is_side();
        let live = main && self.is_live && !working && !exporting && vw > 0 && vh > 0;
        if main {
            self.live.preparing = live && !self.live.ready(scene);
        }
        // Mover el ratón por la interfaz no debe costar un dibujo de la escena.
        // Sin composición da igual en qué fotograma esté lo que no se mueve.
        let nodes = &scene.timeline.steps_at(self.now() as f32)[..];
        let frame = if nodes.is_empty() { 0 } else { self.now() };
        let stage = crate::montage::Stage::within((vw, vh), self.strip.size());
        let show = Shown {
            scene: scene.clone(),
            frame,
            stage,
            selected: self.document.selected(),
            camera,
            size: (vw, vh),
            edit: self.edit.as_ref().map(|e| (e.id, e.mode, e.selection.clone())),
            bone: self.painted_bone(),
            shaped: self.shaped(),
            // De frente a un eje se trabaja mejor con luces de estudio, y los pesos no tienen material.
            style: if self.style == Style::Material && (self.painted_bone().is_some() || !main) { Style::Solid } else { self.style },
            how: (self.taste.creases, self.taste.grid),
        };
        let passes = match show.style {
            _ if !self.taste.soft => 0,
            Style::Material => MATERIAL_PASSES,
            _ => SOFT_PASSES,
        };
        let mut elapsed = None;
        let sight = Sight { frame, camera, size: (vw, vh), stage, fine: if live { 0 } else { 2 } };
        if live && !self.live.preparing {
            self.live.stale |= self.guests.update(scene, nodes, sight, &self.pool);
            let steps = Steps { nodes, frame, guests: self.guests.list() };
            again = self.live.update(scene, steps, camera, (vw, vh), &mut self.view);
            self.shown = None;
            self.soft = Soft::default();
        } else if let Some((_, time)) = self.shown.as_ref().filter(|(s, _)| *s == show && (self.soft.count >= passes || self.press.is_some())) {
            elapsed = Some(*time);
        } else {
            let still = self.shown.as_ref().filter(|(s, _)| *s == show).map(|(_, time)| *time);
            self.soft.count = if still.is_some() { self.soft.count + 1 } else { 0 };
            if let (Some(edit), Some((to_world, _))) = (&self.edit, self.edited_transform()) {
                self.pivot = middle(edit, &to_world);
            }
            self.view.resize(vw, vh);
            let weights = self.weight_view();
            // El pelo se destaca con su objeto. Al peinarlo, el contorno de tantas puntas no
            // dejaría verlo, y con las partículas pasa siempre.
            let mut chosen = if self.combing.is_some() { HashSet::new() } else { self.document.selected() };
            chosen.extend(chosen.iter().flat_map(|id| [id.hair(), id.copy()]).collect::<Vec<_>>());
            let mut list = instances(scene, &chosen, &self.pool);
            let mut wires = None;
            self.renderer.overlay.clear();
            if let Some((id, mesh)) = &weights
                && let Some(i) = scene.objects.iter().position(|o| o.id == *id)
            {
                list[i] = Instance { mesh, look: Some(weights::look()), selected: false, ..list[i] };
            }
            if let Some(edit) = &self.edit
                && let Some(i) = scene.objects.iter().position(|o| o.id == edit.id)
            {
                // Con modificadores, los triángulos que se ven son otros.
                let modified = scene.objects[i].modifiers().is_active();
                wires = Some(edit.wires(&list[i].transform));
                list[i].selected = false; // el contorno taparía las aristas
                list[i].highlighted = if modified { &[] } else { edit.highlighted() };
            }
            // Lo que no tiene malla, como un grupo, se señala con tres rayas.
            for o in scene.objects.iter().filter(|o| !o.hidden && o.base().positions().is_empty()) {
                let m = o.transform.matrix();
                let color = if chosen.contains(&o.id) { 0xFFA028 } else { 0x9AA2B1 };
                for way in [vec3(0.3, 0.0, 0.0), vec3(0.0, 0.3, 0.0), vec3(0.0, 0.0, 0.3)] {
                    self.renderer.overlay.push(Mark { from: m.point(way), to: m.point(way * -1.0), color, width: 2 });
                }
            }
            let options = Options { grid: self.taste.grid, ..Default::default() };
            self.renderer.far = (!working && needs_depth(nodes)).then(|| self.renderer.far.take().unwrap_or_default());
            let shine = Shine { style: show.style, world: Some(edilpir_pathtrace::world(scene)), pass: self.soft.count, creases: self.taste.creases };
            self.renderer.render_edited(&list, wires.as_ref(), &camera, options, Some(&shine), &mut self.view);
            if self.soft.count > 0 {
                blend(&mut self.soft.sums, self.view.pixels_mut(), self.soft.count);
                if self.soft.count >= passes {
                    // Terminada, solo hace falta la imagen.
                    (self.soft.sums, self.soft.room) = Default::default();
                }
            } else if self.taste.soft && !working && vw * vh > 0 {
                // Mientras algo se mueve no hay varias que promediar.
                polish(self.view.pixels_mut(), &mut self.soft.room, (vw, vh));
            }
            // Al modelar o esculpir hacen falta los colores tal cual.
            if !working {
                self.guests.update(scene, nodes, sight, &self.pool);
                let steps = Steps { nodes, frame, guests: self.guests.list() };
                let depth = self.renderer.far.as_ref().map(|z| Depth { z, near: camera.near, tan_half_fov: camera.tan_half_fov });
                finish_view(&self.pool, &scene.world.lens, steps, depth, (vw, vh), self.view.pixels_mut());
            }
            self.live.stale |= main;
            let time = start.elapsed().as_secs_f32() * 1e3;
            again = self.soft.count < passes;
            if !again {
                // Ya está suave: lo sumado no hace falta.
                self.soft.sums = Vec::new();
            }
            let time = still.unwrap_or(time);
            elapsed = Some(time);
            self.shown = Some((show, time));
        }
        if let Some(problem) = self.guests.problem() {
            self.message = problem.to_owned();
        }
        (again, elapsed.unwrap_or_else(|| start.elapsed().as_secs_f32() * 1e3))
    }
}

/// Lo redondea a pasos: un cuarto de metro, 15 grados o una décima. Con `along` solo cambia
/// cuánto se mueve y no hacia dónde.
fn exact(motion: &mut Motion, along: bool) {
    let round = |v: f32, step: f32| (v / step).round() * step;
    match motion.kind {
        MotionKind::Move if along => {
            let [x, y, z] = motion.vector;
            let long = (x * x + y * y + z * z).sqrt();
            let part = if long > 0.0 { round(long, 0.25) / long } else { 0.0 };
            motion.vector = motion.vector.map(|v| v * part);
        }
        MotionKind::Move => motion.vector = motion.vector.map(|v| round(v, 0.25)),
        MotionKind::Rotate => motion.amount = round(motion.amount, TAU / 24.0),
        // A cero no se puede escalar.
        MotionKind::Scale => motion.vector = motion.vector.map(|v| if v == 1.0 { v } else { round(v, 0.1).abs().max(0.1).copysign(v) }),
        MotionKind::Amount => motion.amount = round(motion.amount, 0.05),
    }
}

/// Más lejos ya no es un clic.
fn is_far(a: (i32, i32), b: (i32, i32)) -> bool {
    a.0.abs_diff(b.0).max(a.1.abs_diff(b.1)) > 3
}

/// Centro de los elementos elegidos, en el mundo.
fn middle(edit: &EditState, to_world: &Affine) -> Option<Vec3> {
    let positions = Vec3::arrays(&edit.mesh.positions);
    center(&to_world.columns(), positions, edit.vertices()).map(Vec3::from_array)
}

impl Pulled {
    fn new(edit: &EditState, from: &EditMesh, to_world: &Affine, chosen: &[u32], radius: f32) -> Pulled {
        let (vertices, weights) = edit.soft(from, to_world, chosen, radius);
        Pulled { radius, vertices, weights }
    }
}

/// Entre qué valores va la influencia.
const MIN_REACH: f32 = 1e-3;
const MAX_REACH: f32 = 1e4;

fn piece<'a>(mesh: &'a Mesh, to_world: &Affine) -> Piece<'a> {
    // SAFETY: los triángulos de una malla solo usan vértices suyos.
    unsafe { Piece::new(Vec3::arrays(mesh.positions()), mesh.triangles(), to_world.columns()) }
}

fn circle(ui: &mut Ui, area: Rect, (x, y): (f32, f32), radius: f32) {
    let at = |i: usize| {
        let (sin, cos) = (i as f32 * TAU / 64.0).sin_cos();
        (x + cos * radius, y + sin * radius)
    };
    (0..64).for_each(|i| ui.canvas.line_in(area, at(i), at(i + 1), TEXT));
}

/// Qué queda seleccionado tras una operación inmediata.
enum After {
    Nothing,
    /// Lo mismo que antes.
    Same,
    Vertex(Option<u32>),
    Edges(Vec<Edge>),
    Face(usize),
    Faces(Vec<usize>),
}

/// Lo que tapa a los elementos que se editan: del objeto en edición cuenta su
/// propia malla y no el resultado de sus modificadores.
fn solid<'a>(scene: &'a Scene, edited: Option<ObjectId>, pool: &Pool) -> Vec<Instance<'a>> {
    let mut list = instances(scene, &HashSet::new(), pool);
    if let Some(i) = scene.objects.iter().position(|o| Some(o.id) == edited) {
        list[i].mesh = scene.objects[i].base();
    }
    list
}

fn touching(mesh: &EditMesh, hit: impl Fn(&[u32]) -> bool) -> HashSet<u32> {
    let faces = mesh.faces.iter().zip(0..);
    faces.filter(|(face, _)| hit(face)).map(|(_, f)| f).collect()
}

/// Más segmentos redondean más, pero con muchas aristas multiplican la malla.
fn max_segments(edges: usize) -> usize {
    (1..=16).rev().find(|n| edges * n * (2 * n + 1) <= 400_000).unwrap_or(1)
}

impl Live {
    fn passes(&self) -> u32 {
        if self.stage == Stage::Full { self.tracer.passes() } else { 0 }
    }

    /// Si la escena se puede dibujar ya. Si no, se está preparando aparte.
    fn ready(&mut self, scene: &Scene) -> bool {
        self.scene.as_ref() == Some(scene) || self.tracer.prepare(scene)
    }

    /// Avanza el render y actualiza `image` cuando hay algo mejor que mostrar.
    /// Devuelve si queda trabajo.
    fn update(&mut self, scene: &Scene, steps: Steps, camera: Camera, (w, h): (usize, usize), image: &mut Image) -> bool {
        let view = Some((camera, w, h));
        let mut new_scene = self.scene.as_ref() != Some(scene);
        // La composición también se hace al final.
        if self.stale || self.frame != steps.frame || self.nodes != steps.nodes {
            self.tracer.set_steps(steps);
            self.frame = steps.frame;
            self.nodes = steps.nodes.to_vec();
            self.stale = true;
        }
        if let Some(old) = self.scene.as_mut().filter(|_| new_scene) {
            // El acabado se aplica al final: no hace falta empezar de nuevo.
            let (before, now) = (old.world.lens, scene.world.lens);
            old.world.lens = now;
            // El montaje y el sonido van aparte.
            old.timeline.clone_from(&scene.timeline);
            new_scene = old != scene || (before.aperture, before.focus) != (now.aperture, now.focus);
            if !new_scene {
                self.tracer.set_finish(&now);
                self.stale = true;
            }
        }
        if new_scene {
            self.tracer.set_scene(scene);
            self.scene = Some(scene.clone());
        }
        // Sin el render la ventana ha podido cambiar de tamaño y volver: sin nada acabado que
        // poner en la imagen, seguiría con el de otra.
        let strange = self.passes() == 0 && (image.width(), image.height()) != (w, h);
        if new_scene || self.view != view || strange {
            // Mientras algo se mueve solo se ve esta versión, que es muy rápida.
            self.view = view;
            self.stage = Stage::Preview;
            self.stale = false;
            let (half_w, half_h) = (w.div_ceil(2), h.div_ceil(2));
            self.tracer.set_view(camera, half_w, half_h);
            self.tracer.advance(Duration::MAX);
            self.tracer.resolve(true, 1.0, &mut self.preview);
            image.resize(w, h);
            edilpir_kernels::render::enlarge(self.preview.pixels(), image.pixels_mut(), (w, h));
            return true;
        }
        if self.stage == Stage::Preview {
            self.stage = Stage::Full;
            self.tracer.set_view(camera, w, h);
        }
        let mut fresh = false;
        if self.tracer.passes() < MAX_PASSES {
            let done = self.tracer.advance(BUDGET);
            let n = self.tracer.passes();
            // Filtrar cuesta más que una pasada: solo cuando la mejora se nota.
            fresh = done && (!self.denoise || n.is_power_of_two() || n.is_multiple_of(64));
        }
        if fresh || (self.stale && self.tracer.passes() > 0) {
            self.tracer.resolve(self.denoise, 1.0, image);
            self.stale = false;
        }
        self.tracer.passes() < MAX_PASSES || self.stale
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use super::panels::Tab;
    use edilpir_geometry::{cube, cylinder, plane, sphere, torus};
    use crate::demo_scene;
    use edilpir_scene::{Hair, PhysicsKind, Texture};

    const SIZE: (usize, usize) = (1280, 800);

    fn editor() -> Editor {
        let mut scene = Scene::default();
        scene.add("Cubo", Arc::new(cube(1.0)), false);
        let mut editor = Editor::new(scene);
        frame(&mut editor);
        editor
    }

    fn frame(e: &mut Editor) -> Option<Request> {
        e.draw(SIZE.0, SIZE.1, 1.0).2
    }

    fn center(e: &Editor) -> (i32, i32) {
        (e.area.x + e.area.w / 2, e.area.y + e.area.h / 2)
    }

    fn click(e: &mut Editor, (x, y): (i32, i32)) -> Option<Request> {
        e.event(Event::MouseDown { button: Button::Left, x, y, modifiers: Modifiers::default() });
        let request = frame(e);
        e.event(Event::MouseUp { button: Button::Left, x, y });
        request.or(frame(e))
    }

    /// Dónde se ve un control, por su nombre y cuántos iguales hay antes.
    fn find(e: &mut Editor, name: &str, nth: usize) -> (i32, i32) {
        edilpir_ui::watch();
        frame(e);
        let r = edilpir_ui::spot(name, nth).unwrap_or_else(|| panic!("no se ve «{name}»"));
        (r.x + r.w / 2, r.y + r.h / 2)
    }

    /// Lo pulsa.
    fn tap(e: &mut Editor, name: &str, nth: usize) -> Option<Request> {
        let at = find(e, name, nth);
        move_to(e, at);
        click(e, at)
    }

    fn move_to(e: &mut Editor, (x, y): (i32, i32)) {
        e.event(Event::MouseMove { x, y, modifiers: Modifiers::default() });
    }

    fn press(e: &mut Editor, key: Key) {
        e.event(Event::Key(key, Modifiers::default()));
    }

    #[test]
    fn the_ring_menu_goes_by_direction() {
        let mut e = Editor::new(crate::new_scene());
        let at = |e: &mut Editor, x: i32, y: i32| {
            e.event(Event::MouseMove { x, y, modifiers: Modifiers::default() });
        };
        // Sin nada elegido, añade formas: la primera está arriba y las demás siguen al reloj.
        e.draw(1000, 700, 1.0);
        at(&mut e, 400, 350);
        press(&mut e, Key::Char('W'));
        e.draw(1000, 700, 1.0);
        at(&mut e, 400, 250);
        e.event(Event::MouseDown { button: Button::Left, x: 400, y: 250, modifiers: Modifiers::default() });
        e.draw(1000, 700, 1.0);
        e.event(Event::MouseUp { button: Button::Left, x: 400, y: 250 });
        assert_eq!(e.document.scene.objects.len(), 1);
        assert!(e.shell.menu == Menu::None && &*e.document.scene.objects[0].name == "Cubo");
        // Con algo elegido, a la derecha está escalar. Las flechas también valen.
        press(&mut e, Key::Char('W'));
        press(&mut e, Key::Down);
        e.draw(1000, 700, 1.0);
        press(&mut e, Key::Down);
        e.draw(1000, 700, 1.0);
        press(&mut e, Key::Down);
        press(&mut e, Key::Enter);
        e.draw(1000, 700, 1.0);
        assert!(e.modal.as_ref().is_some_and(|m| m.tool == Tool::Scale));
        press(&mut e, Key::Escape);
        // Pulsar en el centro lo cierra sin hacer nada.
        press(&mut e, Key::Char('W'));
        e.draw(1000, 700, 1.0);
        e.event(Event::MouseDown { button: Button::Left, x: 400, y: 250, modifiers: Modifiers::default() });
        e.draw(1000, 700, 1.0);
        assert!(e.shell.menu == Menu::None && e.modal.is_none());
    }

    fn position(e: &Editor) -> Vec3 {
        e.document.scene.objects[0].transform.position
    }

    #[test]
    fn select_move_along_axis_and_undo() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        assert_eq!(e.document.selection(), Some(e.document.scene.objects[0].id));

        press(&mut e, Key::Char('G'));
        press(&mut e, Key::Char('X'));
        move_to(&mut e, (c.0 + 100, c.1));
        frame(&mut e);
        assert!(position(&e).x.abs() > 0.1);
        assert_eq!((position(&e).y, position(&e).z), (0.0, 0.0));
        press(&mut e, Key::Enter);
        e.step_history(true);
        assert_eq!(position(&e), Vec3::ZERO);
        e.step_history(false);
        assert!(position(&e).x.abs() > 0.1);
    }

    #[test]
    fn free_move_follows_the_cursor() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        press(&mut e, Key::Char('G'));
        move_to(&mut e, (c.0 + 120, c.1 - 70));
        frame(&mut e);
        let (w, h) = (e.area.w as f32, e.area.h as f32);
        let (x, y) = project(&e.orbit.camera(), position(&e), w, h).unwrap();
        assert!((x - w / 2.0 - 120.0).abs() < 1.0 && (y - h / 2.0 + 70.0).abs() < 1.0);
    }

    #[test]
    fn cancelled_and_empty_transforms_leave_no_history() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        for (tool, end) in [('G', Key::Escape), ('R', Key::Escape), ('S', Key::Enter)] {
            press(&mut e, Key::Char(tool));
            if end == Key::Escape {
                move_to(&mut e, (c.0 + 90, c.1 + 40));
                frame(&mut e);
            }
            press(&mut e, end);
            move_to(&mut e, c);
        }
        assert!(!e.document.has_unsaved_changes() && !e.document.undo());
    }

    /// Encontrado por `edilpir-stress`: la posición acababa en NaN.
    #[test]
    fn moving_with_no_visible_area_keeps_the_object_valid() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        press(&mut e, Key::Char('G'));
        for (w, h) in [(1, 1), (900, 30), (100, 700)] {
            e.draw(w, h, 1.0);
            move_to(&mut e, (c.0 + w as i32, c.1));
            e.draw(w, h, 1.0);
            assert!(position(&e).is_finite());
        }
    }

    #[test]
    fn dragging_the_view_orbits_without_selecting() {
        let mut e = editor();
        let c = center(&e);
        let before = e.orbit.camera();
        let (x, y) = c;
        e.event(Event::MouseDown { button: Button::Left, x, y, modifiers: Modifiers::default() });
        move_to(&mut e, (c.0 + 50, c.1));
        e.event(Event::MouseUp { button: Button::Left, x: c.0 + 50, y: c.1 });
        assert_ne!(e.orbit.camera(), before);
        assert_eq!(e.document.selection(), None);
    }

    #[test]
    fn toolbar_adds_and_panel_drag_is_one_undo_step() {
        let mut e = editor();
        tap(&mut e, "Cubo", 0);
        assert_eq!(e.document.scene.objects.len(), 2);

        // Posición X del objeto nuevo.
        let (x, y) = find(&mut e, "X", 0);
        e.event(Event::MouseDown { button: Button::Left, x, y, modifiers: Modifiers::default() });
        frame(&mut e);
        for i in 1..=5 {
            move_to(&mut e, (x + i * 10, y));
            frame(&mut e);
        }
        e.event(Event::MouseUp { button: Button::Left, x: x + 50, y });
        frame(&mut e);
        assert!((e.document.scene.objects[1].transform.position.x - 1.0).abs() < 1e-4);
        assert!(e.document.undo());
        assert_eq!(e.document.scene.objects[1].transform.position.x, 0.0);
    }

    #[test]
    fn tiny_windows_and_live_render_do_not_panic() {
        let mut e = Editor::new(demo_scene());
        for live in [false, true] {
            e.is_live = live;
            for (w, h) in [(1, 1), (300, 60), (377, 59), (400, 200), (640, 480)] {
                (0..3).for_each(|_| assert_eq!(e.draw(w, h, 1.0).0.len(), w * h));
            }
        }
    }

    // ---- modo edición

    /// Cubo en modo edición con elementos del modo indicado.
    fn editing(mode: char) -> Editor {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        press(&mut e, Key::Tab);
        press(&mut e, Key::Char(mode));
        frame(&mut e);
        e
    }

    fn state(e: &Editor) -> &EditState {
        e.edit.as_ref().unwrap()
    }

    fn mesh(e: &Editor) -> &Arc<Mesh> {
        &e.document.scene.objects[0].mesh
    }

    fn on_screen(e: &Editor, p: Vec3) -> (i32, i32) {
        let (w, h) = (e.area.w as f32, e.area.h as f32);
        let (x, y) = project(&e.orbit.camera(), p, w, h).unwrap();
        (e.area.x + x.round() as i32, e.area.y + y.round() as i32)
    }

    /// Cuerpo cerrado: cada arista la recorren dos caras en sentidos opuestos.
    fn assert_closed(mesh: &EditMesh) {
        let mut sides = HashSet::new();
        for face in mesh.faces.iter() {
            for (&a, &b) in face.iter().zip(face.iter().cycle().skip(1)) {
                assert!(sides.insert((a, b)));
            }
        }
        assert!(sides.iter().all(|&(a, b)| sides.contains(&(b, a))));
    }

    #[test]
    fn picks_only_visible_elements_and_shift_adds() {
        let mut e = editing('1');
        let eye = e.orbit.camera().eye;
        let near = |p: Vec3| (p - eye).length();
        let mut corners = state(&e).mesh.positions.clone();
        corners.sort_by(|&a, &b| near(a).total_cmp(&near(b)));
        let at = on_screen(&e, corners[0]);
        click(&mut e, at);
        assert_eq!(state(&e).vertices().len(), 1);
        let v = state(&e).vertices()[0] as usize;
        assert_eq!(state(&e).mesh.positions[v], corners[0]);

        let (x, y) = on_screen(&e, corners[1]);
        let modifiers = Modifiers { shift: true, ..Default::default() };
        e.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
        e.event(Event::MouseUp { button: Button::Left, x, y });
        assert_eq!(state(&e).vertices().len(), 2);

        // El vértice más lejano está tapado por el cubo.
        let hidden = on_screen(&e, corners[7]);
        click(&mut e, hidden);
        assert!(state(&e).vertices().iter().all(|&v| state(&e).mesh.positions[v as usize] != corners[7]));

        // El punto medio de una arista visible la selecciona en su modo.
        press(&mut e, Key::Char('2'));
        let middle = on_screen(&e, (corners[0] + corners[1]) * 0.5);
        click(&mut e, middle);
        let ends: Vec<Vec3> =
            state(&e).vertices().iter().map(|&v| state(&e).mesh.positions[v as usize]).collect();
        assert!(ends.len() == 2 && ends.contains(&corners[0]) && ends.contains(&corners[1]));
    }

    #[test]
    fn extrude_follows_the_normal_and_is_one_undo_step() {
        let mut e = editing('3');
        let c = center(&e);
        click(&mut e, c);
        let face = state(&e).faces()[0];
        let normal = state(&e).mesh.normal(face).normalized();
        let original = mesh(&e).clone();
        press(&mut e, Key::Char('E'));
        let from = on_screen(&e, Vec3::ZERO);
        let to = on_screen(&e, normal * 0.5);
        move_to(&mut e, (c.0 + to.0 - from.0, c.1 + to.1 - from.1));
        frame(&mut e);
        press(&mut e, Key::Enter);
        let edited = &state(&e).mesh;
        assert_eq!((edited.faces.len(), edited.positions.len()), (10, 12));
        assert_closed(edited);
        let reach = edited.positions.iter().map(|p| p.dot(normal)).fold(0.0, f32::max);
        assert!(reach > 0.6);
        // La cara nueva sigue seleccionada y mira igual.
        let top = state(&e).faces();
        assert!(top.len() == 1 && edited.normal(top[0]).normalized().dot(normal) > 0.999);

        assert!(e.document.undo());
        frame(&mut e);
        assert!(Arc::ptr_eq(mesh(&e), &original));
        assert_eq!(state(&e).mesh.faces.len(), 6);
        assert!(!e.document.undo());
    }

    #[test]
    fn cancelled_edits_restore_mesh_selection_and_history() {
        let mut e = editing('3');
        let c = center(&e);
        click(&mut e, c);
        let (before, selection) = (mesh(&e).clone(), state(&e).selection.clone());
        for tool in ["E", "I", "B", "G", "R", "S"] {
            for end in [Key::Escape, Key::Enter] {
                move_to(&mut e, c);
                press(&mut e, Key::Char(tool.chars().next().unwrap()));
                assert!(e.modal.is_some(), "{tool}");
                if end == Key::Escape {
                    move_to(&mut e, (c.0 + 60, c.1 + 30));
                    frame(&mut e);
                    assert!(!Arc::ptr_eq(mesh(&e), &before), "{tool}");
                }
                press(&mut e, end);
                assert!(Arc::ptr_eq(mesh(&e), &before), "{tool}");
                assert_eq!(state(&e).selection, selection, "{tool}");
                assert!(!e.document.undo(), "{tool}");
            }
        }
    }

    #[test]
    fn inset_bevel_and_loop_cut_keep_the_body_closed() {
        for (mode, tool, faces) in [('3', 'I', 10), ('2', 'B', 7)] {
            let mut e = editing(mode);
            let c = center(&e);
            if mode == '3' {
                click(&mut e, c);
            } else {
                let one = state(&e).mesh.edges()[0];
                e.edit.as_mut().unwrap().select_edges(&[one]);
            }
            press(&mut e, Key::Char(tool));
            move_to(&mut e, (c.0 + 30, c.1));
            move_to(&mut e, (c.0 + 20, c.1));
            press(&mut e, Key::Enter);
            assert_eq!(state(&e).mesh.faces.len(), faces, "{tool}");
            assert_closed(&state(&e).mesh);
            assert!(!state(&e).is_empty());
            assert!(e.document.undo() && !e.document.undo());
        }
        let mut e = editing('2');
        let one = state(&e).mesh.edges()[0];
        e.edit.as_mut().unwrap().select_edges(&[one]);
        press(&mut e, Key::Char('K'));
        assert_eq!((state(&e).mesh.faces.len(), state(&e).edges().len()), (10, 4));
        assert_closed(&state(&e).mesh);
    }

    #[test]
    fn delete_a_face_and_fill_the_hole() {
        let mut e = editing('3');
        let c = center(&e);
        click(&mut e, c);
        let face = state(&e).faces()[0];
        let corners = state(&e).mesh.faces[face].to_vec();
        press(&mut e, Key::Delete);
        assert_eq!(state(&e).mesh.faces.len(), 5);
        press(&mut e, Key::Char('1'));
        let hole = Selection::of_edges(
            Mode::Vertex,
            &[edge(corners[0], corners[1]), edge(corners[2], corners[3])],
        );
        e.edit.as_mut().unwrap().restore(hole);
        press(&mut e, Key::Char('F'));
        assert_eq!(state(&e).mesh.faces.len(), 6);
        assert_closed(&state(&e).mesh);
    }

    #[test]
    fn edit_mode_ends_with_its_object() {
        let mut e = editing('1');
        press(&mut e, Key::Tab);
        assert!(e.edit.is_none());
        press(&mut e, Key::Tab);
        assert!(e.edit.is_some());
        e.document.select(None);
        frame(&mut e);
        assert!(e.edit.is_none());
        press(&mut e, Key::Tab);
        assert!(e.edit.is_none());
    }

    #[test]
    fn big_meshes_are_prepared_without_blocking() {
        let mut scene = Scene::default();
        scene.add("Toro", Arc::new(torus(1.0, 0.4, 400, 200)), true);
        let mut e = Editor::new(scene);
        let (sender, woken) = std::sync::mpsc::channel();
        let sender = std::sync::Mutex::new(sender);
        e.set_waker(Arc::new(move || _ = sender.lock().unwrap().send(())));
        e.is_live = true;
        frame(&mut e);
        assert!(e.is_preparing());
        woken.recv_timeout(Duration::from_secs(60)).unwrap();
        frame(&mut e);
        assert!(!e.is_preparing());
    }

    // ---- varios objetos, recuadro y valores escritos

    fn write(e: &mut Editor, text: &str) {
        text.chars().for_each(|c| press(e, Key::Char(c)));
    }

    /// Arrastra con Ctrl entre dos puntos de la ventana.
    fn drag_box(e: &mut Editor, (x, y): (i32, i32), to: (i32, i32), shift: bool) {
        let modifiers = Modifiers { ctrl: true, shift };
        e.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
        e.event(Event::MouseMove { x: to.0, y: to.1, modifiers });
        frame(e);
        e.event(Event::MouseUp { button: Button::Left, x: to.0, y: to.1 });
        frame(e);
    }

    /// Tres cubos separados a lo largo de X.
    fn three() -> Editor {
        let mut scene = Scene::default();
        let mesh = Arc::new(cube(1.0));
        for x in [-3.0, 0.0, 3.0] {
            scene.add("Cubo", mesh.clone(), false).transform.position.x = x;
        }
        let mut e = Editor::new(scene);
        frame(&mut e);
        e
    }

    fn everything(e: &Editor) -> [(i32, i32); 2] {
        let r = e.area;
        [(r.x + 1, r.y + 1), (r.x + r.w - 2, r.y + r.h - 2)]
    }

    #[test]
    fn box_and_shift_select_several_objects() {
        let mut e = three();
        let view = e.orbit.camera();
        let [a, b] = everything(&e);
        drag_box(&mut e, a, b, false);
        assert_eq!(e.document.selected().len(), 3);
        assert_eq!(e.orbit.camera(), view, "el recuadro no gira la vista");
        // Uno pequeño sobre el centro del cubo de la izquierda.
        let left = on_screen(&e, vec3(-3.0, 0.0, 0.0));
        drag_box(&mut e, (left.0 - 5, left.1 - 5), (left.0 + 5, left.1 + 5), false);
        let ids: Vec<ObjectId> = e.document.scene.objects.iter().map(|o| o.id).collect();
        assert_eq!(e.document.selected(), HashSet::from([ids[0]]));
        let right = on_screen(&e, vec3(3.0, 0.0, 0.0));
        drag_box(&mut e, (right.0 - 5, right.1 - 5), (right.0 + 5, right.1 + 5), true);
        assert_eq!(e.document.selected(), HashSet::from([ids[0], ids[2]]));
        // La tecla C prepara un recuadro sin Ctrl; Esc lo cancela.
        press(&mut e, Key::Char('C'));
        assert!(e.box_armed);
        press(&mut e, Key::Escape);
        assert!(!e.box_armed && e.document.selected().len() == 2);
    }

    #[test]
    fn several_objects_transform_around_their_center() {
        let mut e = three();
        let at = |e: &Editor| -> Vec<Vec3> {
            e.document.scene.objects.iter().map(|o| o.transform.position).collect()
        };
        press(&mut e, Key::Char('A'));
        press(&mut e, Key::Char('R'));
        press(&mut e, Key::Char('Y'));
        write(&mut e, "90");
        press(&mut e, Key::Enter);
        let p = at(&e);
        assert!((p[0] - vec3(0.0, 0.0, 3.0)).length() < 1e-4, "{p:?}");
        assert!((p[2] - vec3(0.0, 0.0, -3.0)).length() < 1e-4, "{p:?}");
        assert!((e.document.scene.objects[1].transform.rotation.y.to_degrees() - 90.0).abs() < 1e-3);

        press(&mut e, Key::Char('S'));
        write(&mut e, ".5");
        press(&mut e, Key::Enter);
        assert!((at(&e)[0] - vec3(0.0, 0.0, 1.5)).length() < 1e-4);
        assert!(e.document.undo() && e.document.undo() && !e.document.undo());
        assert_eq!(at(&e), [vec3(-3.0, 0.0, 0.0), Vec3::ZERO, vec3(3.0, 0.0, 0.0)]);

        press(&mut e, Key::Delete);
        assert!(e.document.scene.objects.is_empty());
        assert!(e.document.undo() && e.document.selected().len() == 3);
        e.duplicate();
        assert!(e.document.scene.objects.len() == 6 && e.document.selected().len() == 3);
    }

    #[test]
    fn typed_values_are_exact_and_win_over_the_mouse() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        press(&mut e, Key::Char('G'));
        write(&mut e, "Z2.55");
        press(&mut e, Key::Backspace);
        press(&mut e, Key::Char('-'));
        move_to(&mut e, (c.0 + 200, c.1 + 90));
        press(&mut e, Key::Enter);
        assert_eq!(position(&e), vec3(0.0, 0.0, -2.5));

        // Extruir una cara 1 exactamente, por su normal.
        let mut e = editing('3');
        click(&mut e, c);
        press(&mut e, Key::Char('E'));
        write(&mut e, "1");
        press(&mut e, Key::Enter);
        let (lo, hi) = mesh(&e).bounds().unwrap();
        let size = hi - lo;
        assert!((size.x * size.y * size.z - 2.0).abs() < 1e-4, "{size:?}");
    }

    #[test]
    fn panel_fields_accept_typed_values() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        let field = find(&mut e, "X", 0);
        click(&mut e, field);
        assert!(e.input.is_typing());
        // Las letras no son atajos mientras se escribe.
        write(&mut e, "X4.25");
        press(&mut e, Key::Tab);
        frame(&mut e);
        write(&mut e, "-1");
        press(&mut e, Key::Enter);
        frame(&mut e);
        assert_eq!(position(&e), vec3(4.25, -1.0, 0.0));
        assert!(!e.input.is_typing());
        assert!(e.document.undo() && e.document.undo() && !e.document.undo());
        // Pulsar en la vista acepta lo escrito.
        click(&mut e, field);
        write(&mut e, "2");
        let corner = everything(&e)[0];
        click(&mut e, corner);
        assert_eq!(position(&e).x, 2.0);
    }

    #[test]
    fn box_selects_only_visible_elements() {
        for (mode, count) in [('1', 7), ('2', 9), ('3', 3)] {
            let mut e = editing(mode);
            let [a, b] = everything(&e);
            drag_box(&mut e, a, b, false);
            let s = state(&e);
            let found = match mode {
                '1' => s.vertices().len(),
                '2' => s.edges().len(),
                _ => s.faces().len(),
            };
            assert_eq!(found, count, "modo {mode}");
            assert!(e.document.selection().is_some());
        }
    }

    #[test]
    fn the_wheel_changes_bevel_segments() {
        let mut e = editing('2');
        let one = state(&e).mesh.edges()[0];
        e.edit.as_mut().unwrap().select_edges(&[one]);
        let view = e.orbit.camera();
        press(&mut e, Key::Char('B'));
        write(&mut e, ".2");
        (0..3).for_each(|_| _ = e.event(Event::Wheel(1.0, Modifiers::default())));
        press(&mut e, Key::Enter);
        assert_eq!(state(&e).mesh.faces.len(), 6 + 4);
        assert_eq!(e.orbit.camera(), view);
        assert_closed(&state(&e).mesh);
        assert!(e.document.undo() && !e.document.undo());
    }

    // ---- cuchillo y texturas

    #[test]
    fn the_knife_cuts_what_is_visible_or_everything() {
        for through in [false, true] {
            let mut e = editing('2');
            // Una vertical de lado a lado, algo separada del centro.
            let x = center(&e).0 + 40;
            press(&mut e, Key::Char('L'));
            if through {
                press(&mut e, Key::Char('T'));
            }
            let (top, bottom) = (e.area.y + 2, e.area.y + e.area.h - 2);
            click(&mut e, (x, top));
            assert!(e.knife.is_some());
            click(&mut e, (x, bottom));
            assert!(e.knife.is_none());
            assert_closed(&state(&e).mesh);
            // Alrededor del cubo hay cuatro caras; desde aquí se ven dos.
            let expected = if through { 10 } else { 8 };
            assert_eq!(state(&e).mesh.faces.len(), expected);
            assert!(!state(&e).edges().is_empty());
            assert!(e.document.undo() && !e.document.undo());
        }
    }

    #[test]
    fn the_knife_snaps_to_vertices() {
        let mut e = editing('1');
        let eye = e.orbit.camera().eye;
        let mut top: Vec<Vec3> =
            state(&e).mesh.positions.iter().copied().filter(|p| p.y > 0.0).collect();
        top.sort_by(|&a, &b| (a - eye).length().total_cmp(&(b - eye).length()));
        // La diagonal de la cara superior que cruza la vista.
        let [a, b] = [on_screen(&e, top[1]), on_screen(&e, top[2])];
        press(&mut e, Key::Char('L'));
        click(&mut e, (a.0 + 4, a.1 + 3));
        click(&mut e, (b.0 - 4, b.1 + 3));
        let mesh = &state(&e).mesh;
        assert_eq!((mesh.positions.len(), mesh.faces.len()), (8, 7), "{}", e.message);
        assert_closed(mesh);
        // Un corte por el aire no hace nada ni deja historial.
        press(&mut e, Key::Char('L'));
        let (x, y) = (e.area.x + 3, e.area.y + 3);
        click(&mut e, (x, y));
        click(&mut e, (x + 50, y));
        assert_eq!(state(&e).mesh.faces.len(), 7);
        assert!(e.document.undo() && !e.document.undo());
    }

    #[test]
    fn images_apply_to_the_selection_and_can_be_undone() {
        let folder = std::env::temp_dir().join(format!("edilpir-textura-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let path = folder.join("roja.png");
        let mut image = Image::new(4, 4);
        image.pixels_mut().fill(0xFF0000);
        crate::save_png(&path, &image).unwrap();
        let mut e = three();
        let all = |e: &Editor, color| {
            e.document.scene.objects.iter().all(|o| o.average_color() == color)
        };
        e.event(Event::FileDropped(path.clone()));
        assert!(all(&e, [0.7; 3]), "sin selección no se aplica");
        press(&mut e, Key::Char('A'));
        e.event(Event::FileDropped(path));
        assert!(all(&e, [0.7, 0.0, 0.0]));
        assert!(e.document.undo() && all(&e, [0.7; 3]));
        e.set_texture(&folder.join("no-existe.png"), Slot::Color);
        assert!(!e.document.undo(), "un error no deja historial");
        std::fs::remove_dir_all(&folder).unwrap();
    }

    #[test]
    fn modifiers_change_the_result_but_not_the_mesh() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        let original = mesh(&e).clone();
        tap(&mut e, "Modificadores", 0);
        tap(&mut e, "X", 0); // espejo
        tap(&mut e, "1", 0); // un nivel de suavizado
        let faces = |e: &Editor| e.document.scene.objects[0].mesh.face_count();
        let base = |e: &Editor| e.document.scene.objects[0].base().clone();
        assert!(Arc::ptr_eq(&base(&e), &original));
        assert_eq!(faces(&e), 10 * 4);

        // Se edita la malla de partida y el resultado se pone al día.
        press(&mut e, Key::Tab);
        assert_eq!(state(&e).mesh.faces.len(), 6);
        press(&mut e, Key::Char('3'));
        press(&mut e, Key::Char('A'));
        press(&mut e, Key::Char('I'));
        write(&mut e, "0.1");
        press(&mut e, Key::Enter);
        frame(&mut e);
        assert_eq!(state(&e).mesh.faces.len(), base(&e).face_count());
        assert!(base(&e).face_count() > 6 && faces(&e) > 40);
        press(&mut e, Key::Tab);

        let shown = faces(&e);
        tap(&mut e, "Aplicar a la malla", 0);
        assert_eq!((faces(&e), base(&e).face_count()), (shown, shown));
        assert!(!e.document.scene.objects[0].modifiers().is_active());
        for _ in 0..4 {
            assert!(e.document.undo());
        }
        assert!(!e.document.undo() && Arc::ptr_eq(mesh(&e), &original));
    }

    /// Reutilizar la vista no debe dejarla nunca anticuada.
    #[test]
    fn the_view_is_reused_only_while_nothing_changes() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        // Parado, cada fotograma suaviza un poco más; después ya no se dibuja.
        for _ in 0..=SOFT_PASSES {
            frame(&mut e);
        }
        // Con la marca se sabe si se ha vuelto a dibujar.
        let redrawn = |e: &mut Editor, what: &str, expected: bool| {
            e.view.pixels_mut()[0] = 0x123456;
            frame(e);
            assert_eq!(e.view.pixels()[0] != 0x123456, expected, "{what}");
        };
        redrawn(&mut e, "nada", false);
        move_to(&mut e, (1300, 300));
        redrawn(&mut e, "ratón", false);
        let id = e.document.scene.objects[0].id;
        e.document.scene.get_mut(id).unwrap().material.color = [0.1; 3];
        redrawn(&mut e, "objeto", true);
        e.orbit.zoom(1.0);
        redrawn(&mut e, "cámara", true);
        press(&mut e, Key::Tab);
        redrawn(&mut e, "modo edición", true);
        press(&mut e, Key::Char('A'));
        redrawn(&mut e, "elementos", true);
        press(&mut e, Key::Char('3'));
        redrawn(&mut e, "tipo de elemento", true);
        press(&mut e, Key::Tab);
        redrawn(&mut e, "fin de la edición", true);
        press(&mut e, Key::Char('V'));
        frame(&mut e);
        press(&mut e, Key::Char('V'));
        redrawn(&mut e, "fin del render", true);
        e.document.select(None);
        redrawn(&mut e, "selección", true);
        for _ in 0..=SOFT_PASSES {
            frame(&mut e);
        }
        redrawn(&mut e, "nada al final", false);
    }

    // ---- la interfaz

    /// Deja que termine el giro de la cámara.
    /// Los huecos que separan los paneles a lo ancho.
    const GAPS: i32 = 16;

    fn settle(e: &mut Editor) {
        while e.flight.is_some() {
            frame(e);
        }
    }

    #[test]
    fn dragging_an_arrow_moves_along_its_axis_in_one_step() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        // La punta de la flecha X está donde se ve; se busca por el eje.
        let line: Vec<_> = (1..60).map(|i| on_screen(&e, vec3(i as f32 * 0.05, 0.0, 0.0))).collect();
        let on_arrow = |p: &&(i32, i32)| {
            e.input.mouse = (**p).into();
            e.grip() == Some((Tool::Move, Axis::World(0)))
        };
        let at = *line.iter().filter(on_arrow).last().unwrap();
        drag_from(&mut e, at, (at.0 + 60, at.1 + 30));
        let p = position(&e);
        assert!(p.x > 0.1 && (p.y, p.z) == (0.0, 0.0), "{p:?}");
        assert!(e.modal.is_none() && e.document.undo() && !e.document.undo());
        // El centro, sin arrastrar, sigue siendo un clic.
        frame(&mut e);
        e.input.mouse = c.into();
        assert_eq!(e.grip(), Some((Tool::Move, Axis::Free)));
        click(&mut e, c);
        assert!(e.document.selection().is_some() && !e.document.undo());
        // Con el botón derecho se cancela.
        e.event(Event::MouseDown { button: Button::Left, x: c.0, y: c.1, modifiers: Modifiers::default() });
        move_to(&mut e, (c.0 + 80, c.1));
        frame(&mut e);
        assert!(position(&e) != Vec3::ZERO);
        e.event(Event::MouseDown { button: Button::Right, x: c.0, y: c.1, modifiers: Modifiers::default() });
        assert!(position(&e) == Vec3::ZERO && !e.document.undo());
        // En modo selección no hay nada que agarrar.
        tap(&mut e, "Seleccionar", 0);
        e.input.mouse = c.into();
        assert_eq!(e.grip(), None);
    }

    #[test]
    fn handles_scale_turn_and_move_elements() {
        let mut e = editing('3');
        let c = center(&e);
        click(&mut e, c);
        let before = mesh(&e).clone();
        for (tool, by) in [("Escalar", (40, 40)), ("Mover", (30, 0))] {
            tap(&mut e, tool, 0);
            let pivot = on_screen(&e, e.pivot.unwrap());
            drag_from(&mut e, pivot, (pivot.0 + by.0, pivot.1 + by.1));
            assert!(!Arc::ptr_eq(mesh(&e), &before), "{tool}");
            assert!(e.document.undo() && !e.document.undo(), "{tool}");
            frame(&mut e);
        }
        press(&mut e, Key::Tab);
        tap(&mut e, "Rotar", 0);
        let pivot = on_screen(&e, Vec3::ZERO);
        let ring = pivot.0 + (17.0 * 5.0 * 1.18) as i32;
        drag_from(&mut e, (ring, pivot.1), (pivot.0, pivot.1 + 100));
        assert!(e.document.scene.objects[0].transform.rotation != Vec3::ZERO);
    }

    #[test]
    fn the_axis_ball_and_the_number_pad_change_the_view() {
        let mut e = editor();
        let looks = |e: &Editor, d: Vec3| e.orbit.camera().forward.dot(d) > 0.9999;
        for (key, ctrl, d) in [
            ('1', false, vec3(0.0, 0.0, -1.0)),
            ('1', true, vec3(0.0, 0.0, 1.0)),
            ('3', false, vec3(-1.0, 0.0, 0.0)),
            ('3', true, vec3(1.0, 0.0, 0.0)),
            ('7', false, vec3(0.0, -1.0, 0.0)),
            ('7', true, vec3(0.0, 1.0, 0.0)),
        ] {
            e.event(Event::Key(Key::Pad(key), Modifiers { ctrl, shift: false }));
            settle(&mut e);
            assert!(looks(&e, d), "{key} {ctrl}");
        }
        press(&mut e, Key::Pad('1'));
        settle(&mut e);
        // De frente, X queda a la derecha de la bola.
        let radius = 17.0 * 2.5;
        let ball = (e.area.x + e.area.w - (radius * 1.25) as i32, e.area.y + (radius * 1.25 + 17.0 * 2.1) as i32);
        click(&mut e, (ball.0 + (radius * 0.76) as i32, ball.1));
        settle(&mut e);
        assert!(looks(&e, vec3(-1.0, 0.0, 0.0)));
        // Arrastrarla gira la vista. Nada de esto elige ni cambia nada.
        let before = e.orbit.camera();
        drag_from(&mut e, ball, (ball.0 + 40, ball.1 + 9));
        assert!(e.orbit.camera() != before && e.document.selection().is_none() && !e.document.undo());
        // Mientras se escribe, son cifras.
        e.document.select(Some(ObjectId(0)));
        press(&mut e, Key::Char('G'));
        press(&mut e, Key::Pad('7'));
        press(&mut e, Key::Enter);
        assert_eq!(position(&e).x, 7.0);
    }

    #[test]
    fn the_orthographic_view_draws_picks_and_edits_like_the_other() {
        let mut e = editor();
        press(&mut e, Key::Pad('1'));
        settle(&mut e);
        assert!(e.orbit.is_flat());
        // Girar devuelve la perspectiva, salvo que se haya elegido a propósito.
        e.orbit.rotate(100.0, 40.0);
        assert!(!e.orbit.is_flat());
        press(&mut e, Key::Pad('5'));
        e.orbit.rotate(10.0, 0.0);
        assert!(e.orbit.is_flat());
        frame(&mut e);
        let at = center(&e);
        click(&mut e, at);
        assert_eq!(e.document.selection(), Some(ObjectId(0)));
        // Se mueve lo que recorre el ratón.
        let before = position(&e);
        press(&mut e, Key::Char('G'));
        move_to(&mut e, (at.0 + 50, at.1 - 30));
        click(&mut e, (at.0 + 50, at.1 - 30));
        let (w, h) = (e.area.w as f32, e.area.h as f32);
        let camera = e.orbit.camera();
        let [a, b] = [before, position(&e)].map(|p| project(&camera, p, w, h).unwrap());
        assert!((b.0 - a.0 - 50.0).abs() < 1.0 && (b.1 - a.1 + 30.0).abs() < 1.0, "{a:?} {b:?}");
        // De las doce aristas del cubo se ven nueve, y solo esas se marcan.
        e.document.undo();
        press(&mut e, Key::Tab);
        press(&mut e, Key::Char('2'));
        e.orbit.zoom(-6.0);
        frame(&mut e);
        let area = e.area;
        press(&mut e, Key::Char('C'));
        drag_from(&mut e, (area.x + 2, area.y + 200), (area.x + area.w - 2, area.y + area.h - 2));
        assert_eq!(e.edit.as_ref().unwrap().selection.0.len(), 18, "dos vértices por arista");
    }

    #[test]
    fn solids_are_combined_into_the_last_one_in_one_step() {
        let mut e = editor();
        let other = e.document.scene.add("Cubo", Arc::new(cube(1.0)), false);
        other.transform.position = vec3(0.5, 0.5, 0.5);
        other.transform.scale = vec3(-1.0, 1.0, 1.0);
        let ids: Vec<ObjectId> = e.document.scene.objects.iter().map(|o| o.id).collect();
        e.document.select(Some(ids[0]));
        press(&mut e, Key::Char('Q'));
        let at = center(&e);
        e.shell.open(Menu::Context, at);
        tap(&mut e, "Restar sólidos", 0);
        assert!(e.document.scene.objects.len() == 2 && !e.document.undo());
        for (how, faces) in [("Unir sólidos", 12), ("Restar sólidos", 9), ("Dejar lo común", 6)] {
            e.document.select_all([ids[1], ids[0]]);
            let at = center(&e);
            e.shell.open(Menu::Context, at);
            tap(&mut e, how, 0);
            let [left] = &e.document.scene.objects[..] else { panic!("{how}") };
            assert!(left.id == ids[0] && left.mesh.face_count() == faces, "{how} {}", left.mesh.face_count());
            assert!(e.document.undo() && e.document.scene.objects.len() == 2);
        }
    }

    #[test]
    fn a_piece_cuts_without_being_applied() {
        let mut e = editor();
        let body = e.document.scene.objects[0].id;
        let other = e.document.scene.add("Pieza", Arc::new(cube(0.5)), false);
        other.transform.position = vec3(0.0, 0.0, 0.5);
        let piece = other.id;
        let faces = |e: &mut Editor| e.display().get(body).unwrap().mesh.face_count();
        let before = faces(&mut e);
        e.document.select_all([piece, body]);
        let at = center(&e);
        e.shell.open(Menu::Context, at);
        tap(&mut e, "Restar sin aplicar", 0);
        assert!(faces(&mut e) > before && e.document.scene.get(body).unwrap().mesh.face_count() == before);
        assert_eq!(e.document.selection(), Some(piece));
        frame(&mut e);
        // Se pulsa en su contorno: una esquina suya, proyectada.
        e.document.select(None);
        let corner = project(&e.orbit.camera(), vec3(0.25, 0.25, 0.75), e.area.w as f32, e.area.h as f32).unwrap();
        let corner = (corner.0 as i32 + e.area.x, corner.1 as i32 + e.area.y);
        click(&mut e, corner);
        assert_eq!(e.document.selection(), Some(piece));
        // Al modelar el cuerpo se ve entero.
        e.document.select(Some(body));
        press(&mut e, Key::Tab);
        assert_eq!(faces(&mut e), before);
        press(&mut e, Key::Tab);
        assert!(faces(&mut e) > before);
        // Copiados juntos, cada pieza con su cuerpo.
        e.document.select_all([piece, body]);
        press(&mut e, Key::Escape);
        e.document.select_all([piece, body]);
        e.duplicate();
        press(&mut e, Key::Enter);
        let links: Vec<_> = e.document.scene.objects.iter().map(|o| o.link().map(|l| l.0)).collect();
        assert_eq!(links, [None, Some(body), None, Some(e.document.scene.objects[2].id)]);
        assert!(e.document.undo());
        // Soltarla, deshacer, y aplicarla.
        e.document.select(Some(piece));
        e.relink(None);
        assert_eq!(faces(&mut e), before);
        assert!(e.document.undo());
        e.document.select(Some(piece));
        e.relink(Some(Solid::Join));
        let joined = faces(&mut e);
        e.document.select(Some(body));
        e.apply_links();
        assert!(e.document.scene.objects.len() == 1 && joined != before);
        assert_eq!(e.document.scene.objects[0].mesh.face_count(), joined);
        assert!(e.document.undo() && e.document.scene.objects.len() == 2);
        // Sin el cuerpo, la pieza es un objeto como los demás.
        e.document.select(Some(body));
        press(&mut e, Key::Delete);
        assert!(!e.display().get(piece).unwrap().hidden);
    }

    #[test]
    fn four_views_share_the_scene_and_keep_their_cameras() {
        let mut e = editor();
        let before = e.orbit.camera();
        press(&mut e, Key::Char('Q'));
        frame(&mut e);
        let whole = e.panes.whole;
        let at = |right: i32, down: i32| (whole.x + whole.w * (1 + 2 * right) / 4, whole.y + whole.h * (1 + 2 * down) / 4);
        let places = [(at(0, 0), vec3(0.0, -1.0, 0.0)), (at(0, 1), vec3(0.0, 0.0, -1.0)), (at(1, 1), vec3(-1.0, 0.0, 0.0))];
        // En cada una se elige lo que se ve y arrastrar no la gira.
        for (place, forward) in places {
            e.document.select(None);
            click(&mut e, place);
            assert_eq!(e.document.selection(), Some(ObjectId(0)));
            assert!(e.orbit.camera().forward.dot(forward) > 0.9999 && e.orbit.is_flat() && e.ball().is_none());
            let eye = e.orbit.camera().eye;
            let corner = (e.area.x + 40, e.area.y + 60);
            drag_from(&mut e, corner, (corner.0 + 30, corner.1));
            assert!(e.orbit.camera().forward.dot(forward) > 0.9999 && e.orbit.camera().eye != eye);
        }
        // Desde arriba se mueve en X y Z, aunque el ratón se salga a otra vista.
        move_to(&mut e, at(0, 0));
        press(&mut e, Key::Char('G'));
        move_to(&mut e, at(1, 1));
        frame(&mut e);
        press(&mut e, Key::Enter);
        let p = position(&e);
        assert!(p.x > 0.1 && p.y.abs() < 1e-4 && p.z > 0.1, "{p:?}");
        // La rueda acerca solo la que hay debajo.
        let side = e.orbit.values()[3];
        move_to(&mut e, at(1, 0));
        assert_eq!(e.orbit.camera(), before);
        e.event(Event::Wheel(2.0, Modifiers::default()));
        let main = e.orbit.values()[3];
        move_to(&mut e, at(0, 0));
        assert!(e.orbit.values()[3] == side && main < side);
        // El teclado numérico cambia la principal desde cualquiera.
        press(&mut e, Key::Pad('3'));
        e.in_main(settle);
        assert!(e.main_orbit().camera().forward.x < -0.9999 && e.orbit.camera().forward.y < -0.9999);
        // El render en vivo es de la principal.
        e.is_live = true;
        frame(&mut e);
        assert_eq!((e.view().width(), e.view().height()), (e.live.view.unwrap().1, e.live.view.unwrap().2));
        e.is_live = false;
        // Todo el sitio está repartido, y al volver a una queda la principal.
        for (w, h) in [(1, 1), (300, 200), (701, 503), SIZE] {
            e.draw(w, h, 1.0);
        }
        let camera = e.main_orbit().camera();
        press(&mut e, Key::Char('Q'));
        frame(&mut e);
        assert!(e.area == e.panes.whole && e.orbit.camera() == camera);
    }

    #[test]
    fn applying_the_scale_keeps_the_shape_and_lets_bones_bend() {
        let mut e = editor();
        e.document.select(Some(ObjectId(0)));
        e.document.scene.get_mut(ObjectId(0)).unwrap().transform.scale = vec3(-0.5, 4.0, 0.5);
        let shape = |e: &Editor| {
            let o = &e.document.scene.objects[0];
            let m = o.transform.matrix();
            o.mesh.positions().iter().map(|&p| m.point(p)).collect::<Vec<_>>()
        };
        let before = shape(&e);
        e.event(Event::Key(Key::Char('A'), Modifiers { ctrl: true, shift: false }));
        assert_eq!(e.document.scene.objects[0].transform.scale, vec3(-1.0, 1.0, 1.0));
        assert!(shape(&e).iter().zip(&before).all(|(a, b)| (*a - *b).length() < 1e-5));
        assert!(e.document.undo());
        // Al ir a ponerle huesos se hace solo, y se puede deshacer.
        press(&mut e, Key::Char('H'));
        assert_eq!(e.document.scene.objects[0].transform.scale, vec3(-1.0, 1.0, 1.0));
        press(&mut e, Key::Char('H'));
        assert!(e.document.undo());
        assert_eq!(e.document.scene.objects[0].transform.scale, vec3(-0.5, 4.0, 0.5));
    }

    #[test]
    fn menus_open_run_and_shield_what_is_below() {
        let mut e = editor();
        tap(&mut e, "Archivo", 0);
        assert_eq!(e.shell.menu, Menu::File);
        // Pasar por el siguiente lo cambia, sin pulsar.
        edilpir_ui::watch();
        frame(&mut e);
        let next = edilpir_ui::spot("Añadir", 0).unwrap();
        move_to(&mut e, (next.x + 4, next.y + 4));
        frame(&mut e);
        assert_eq!(e.shell.menu, Menu::Add);
        tap(&mut e, "Esfera", 1);
        assert!(!e.shell.is_open() && e.document.scene.objects.len() == 2);
        assert_eq!(&*e.document.scene.objects[1].name, "Esfera");
        // Con un menú abierto, pulsar en otro sitio solo lo cierra.
        for at in [(20, 230), (1200, 330), center(&e)] {
            tap(&mut e, "Archivo", 0);
            let (scene, chosen) = (e.document.scene.clone(), e.document.selected());
            click(&mut e, at);
            assert!(!e.shell.is_open() && e.document.scene == scene && e.document.selected() == chosen, "{at:?}");
        }
        assert_eq!(tap(&mut e, "Archivo", 0), None);
        assert_eq!(tap(&mut e, "Guardar como...", 0), Some(Request::SaveAs));
        // El del botón derecho elige lo que hay debajo; arrastrando, desplaza la vista.
        e.document.select(None);
        let (x, y) = center(&e);
        let modifiers = Modifiers::default();
        e.event(Event::MouseDown { button: Button::Right, x, y, modifiers });
        e.event(Event::MouseUp { button: Button::Right, x, y });
        assert!(e.shell.menu == Menu::Context && e.document.selection().is_some());
        press(&mut e, Key::Escape);
        e.event(Event::MouseDown { button: Button::Right, x, y, modifiers });
        move_to(&mut e, (x + 30, y));
        e.event(Event::MouseUp { button: Button::Right, x: x + 30, y });
        assert!(!e.shell.is_open());
        // Con las flechas: el tercero de la lista es el cilindro.
        e.event(Event::Key(Key::Char('A'), Modifiers { ctrl: false, shift: true }));
        press(&mut e, Key::Down);
        press(&mut e, Key::Down);
        press(&mut e, Key::Enter);
        frame(&mut e);
        assert_eq!(&*e.document.scene.objects.last().unwrap().name, "Cilindro");
    }

    #[test]
    fn any_action_is_found_by_its_name() {
        let mut e = editor();
        e.document.select(Some(ObjectId(0)));
        press(&mut e, Key::F3);
        // Las letras no son atajos, y los acentos dan igual.
        for c in "EDICION".chars() {
            press(&mut e, Key::Char(c));
            e.event(Event::Text(c));
        }
        press(&mut e, Key::Enter);
        frame(&mut e);
        assert!(e.edit.is_some() && !e.shell.is_open());
        press(&mut e, Key::F3);
        "nada de esto".chars().for_each(|c| drop(e.event(Event::Text(c))));
        press(&mut e, Key::Enter);
        frame(&mut e);
        assert!(e.shell.is_open() && !e.document.undo());
        press(&mut e, Key::Escape);
        assert!(!e.shell.is_open() && e.edit.is_some());
    }

    #[test]
    fn objects_are_renamed_and_hidden_from_the_list() {
        let mut e = editor();
        tap(&mut e, "objeto 0", 0);
        assert_eq!(e.document.selection(), Some(ObjectId(0)));
        // La segunda vez seguida, aunque el ordenador esté ocupado y tarde en llegar.
        let at = find(&mut e, "objeto 0", 0);
        e.last_press = Some((Instant::now(), at));
        tap(&mut e, "objeto 0", 0);
        assert!(e.shell.naming().is_some());
        for _ in 0..9 {
            press(&mut e, Key::Backspace);
        }
        for c in " Baúl X".chars() {
            press(&mut e, Key::Char(c.to_ascii_uppercase()));
            e.event(Event::Text(c));
        }
        frame(&mut e);
        press(&mut e, Key::Enter);
        assert_eq!(&*e.document.scene.objects[0].name, "Baúl X");
        assert!(e.document.undo() && !e.document.undo());
        // Vacío no vale, y Esc lo deja como estaba.
        press(&mut e, Key::F2);
        (0..9).for_each(|_| press(&mut e, Key::Backspace));
        press(&mut e, Key::Enter);
        press(&mut e, Key::F2);
        e.event(Event::Text('x'));
        press(&mut e, Key::Escape);
        assert!(&*e.document.scene.objects[0].name == "Cubo" && !e.document.undo());

        // Oculto no se ve, ni se elige en la vista, ni se edita.
        let c = center(&e);
        let seen = |e: &mut Editor| e.pick(c).is_some();
        assert!(seen(&mut e));
        tap(&mut e, "ojo 0", 0);
        assert!(e.document.scene.objects[0].hidden && e.document.selection().is_none() && !seen(&mut e));
        click(&mut e, c);
        assert_eq!(e.document.selection(), None);
        // Tampoco sale en el render: es el mismo que sin él.
        let render = |scene: &Scene| {
            let mut tracer = PathTracer::new(e.pool.clone());
            tracer.set_scene(scene);
            tracer.set_view(e.orbit.camera(), 32, 32);
            tracer.advance(Duration::MAX);
            let mut image = Image::new(32, 32);
            tracer.resolve(false, 1.0, &mut image);
            image.pixels().to_vec()
        };
        let mut without = e.document.scene.clone();
        without.objects.retain(|_| false);
        assert!(render(&e.document.scene) == render(&without));
        e.document.select(Some(ObjectId(0)));
        for key in ['E', 'H'] {
            press(&mut e, Key::Char(key));
        }
        press(&mut e, Key::Tab);
        assert!(e.edit.is_none() && !e.is_shaping());
        e.event(Event::Key(Key::Char('H'), Modifiers { ctrl: true, shift: false }));
        assert!(!e.document.scene.objects[0].hidden && seen(&mut e));
        assert!(e.document.undo() && e.document.scene.objects[0].hidden);
    }

    #[test]
    fn panels_fold_scroll_and_change_their_size() {
        let mut e = editor();
        e.document.select(Some(ObjectId(0)));
        frame(&mut e);
        let wide = e.area.w;
        edilpir_ui::watch();
        frame(&mut e);
        let edge = edilpir_ui::spot("borde", 0).unwrap();
        drag_from(&mut e, (edge.x + 2, 400), (edge.x - 98, 400));
        assert_eq!(e.area.w, wide - 100);
        drag_from(&mut e, (edge.x - 98, 400), (edge.x + 900, 400));
        assert_eq!(e.area.w, 1280 - 42 - 12 * 17 - GAPS);

        let shown = |e: &mut Editor, name: &str| {
            edilpir_ui::watch();
            frame(e);
            edilpir_ui::spot(name, 0)
        };
        assert!(shown(&mut e, "Y").is_some());
        tap(&mut e, "sección Transformación", 0);
        assert!(shown(&mut e, "Y").is_none() && shown(&mut e, "Oculto").is_some());
        tap(&mut e, "sección Transformación", 0);
        // En una ventana baja se llega a lo de abajo con la rueda.
        let low = |e: &mut Editor| {
            edilpir_ui::watch();
            e.draw(1280, 420, 1.0);
            edilpir_ui::spot("Oculto", 0)
        };
        assert!(low(&mut e).is_none());
        move_to(&mut e, (1200, 380));
        e.event(Event::Wheel(-20.0, Modifiers::default()));
        low(&mut e);
        assert!(low(&mut e).is_some());
        // Con muchos objetos, lo elegido en la vista se ve en la lista.
        for _ in 0..40 {
            e.document.scene.duplicate(ObjectId(0));
        }
        let last = e.document.scene.objects.last().unwrap().id;
        e.document.select(Some(last));
        assert!(shown(&mut e, "objeto 40").is_some() && shown(&mut e, "objeto 0").is_none());
        move_to(&mut e, (1200, 90));
        e.event(Event::Wheel(50.0, Modifiers::default()));
        assert!(shown(&mut e, "objeto 0").is_some());
    }

    // ---- UV e intercambio

    /// Arrastra con el botón izquierdo desde un punto hasta otro.
    fn drag_with(e: &mut Editor, (x, y): (i32, i32), to: (i32, i32), modifiers: Modifiers) {
        move_to(e, (x, y));
        e.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
        frame(e);
        for i in 1..=4 {
            move_to(e, (x + (to.0 - x) * i / 4, y + (to.1 - y) * i / 4));
            frame(e);
        }
        e.event(Event::MouseUp { button: Button::Left, x: to.0, y: to.1 });
        frame(e);
    }

    #[test]
    fn hair_is_added_combed_limited_to_faces_and_undone() {
        let mut e = editor();
        e.side.width = 20.0;
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        let hair = |e: &Editor| e.document.scene.get(id).unwrap().hair().copied();
        tap(&mut e, "Pelo", 0);
        tap(&mut e, "Poner pelo", 0);
        let first = hair(&e).unwrap();
        assert_eq!(e.display().objects.len(), e.document.scene.objects.len() + 1);
        // Pulsar en el pelo es pulsar en su objeto.
        let long = Hair { length: 3.0, fall: 0.0, count: 20_000, ..first };
        e.document.scene.get_mut(id).unwrap().set_hair(Some(long));
        let (w, h) = (e.area.w, e.area.h);
        let hits = (0..w * h / 400).filter_map(|i| e.pick((e.area.x + i * 20 % w, e.area.y + i * 20 / w * 20)));
        let hits: Vec<ObjectId> = hits.take(30).collect();
        assert!(hits.len() > 20 && hits.iter().all(|h| *h == id));
        e.document.scene.get_mut(id).unwrap().set_hair(Some(first));
        // Un deslizador lo peina, y es un solo paso del historial.
        let at = find(&mut e, "Mechones", 0);
        drag_with(&mut e, at, (at.0 + 30, at.1), Modifiers::default());
        assert!(hair(&e).unwrap().clump != first.clump);
        e.step_history(true);
        assert_eq!(hair(&e), Some(first));
        // Sin nada elegido en la malla no cambia dónde crece.
        tap(&mut e, "Selección", 0);
        assert!(e.message.contains("Tab") && e.document.scene.get(id).unwrap().scalp().is_empty());
        press(&mut e, Key::Tab);
        frame(&mut e);
        assert_eq!(e.display().objects.len(), e.document.scene.objects.len());
        press(&mut e, Key::Char('A'));
        tap(&mut e, "Selección", 0);
        assert!(!e.document.scene.get(id).unwrap().scalp().is_empty());
        press(&mut e, Key::Tab);
        frame(&mut e);
        tap(&mut e, "En todo", 0);
        assert!(e.document.scene.get(id).unwrap().scalp().is_empty());
        tap(&mut e, "Quitar el pelo", 0);
        assert!(hair(&e).is_none());
    }

    #[test]
    fn curves_are_shaped_by_dragging_their_points() {
        let mut e = editor();
        e.side.width = 20.0;
        e.add_curve(0);
        frame(&mut e);
        let id = e.document.selection().unwrap();
        let own = |e: &Editor| e.document.scene.share(id).unwrap();
        let knots = |e: &Editor| own(e).curve().unwrap().1.to_vec();
        let at = |e: &Editor, p: [f32; 3]| {
            let (r, p) = (e.area, own(e).transform.matrix().point(Vec3::from_array(p)));
            let (x, y) = project(&e.orbit.camera(), p, r.w as f32, r.h as f32).unwrap();
            (x.round() as i32 + r.x, y.round() as i32 + r.y)
        };
        let start = knots(&e);
        // Pulsar elige; arrastrar lleva el punto bajo el ratón, en un solo paso.
        let from = at(&e, start[2].at);
        drag_with(&mut e, from, (from.0 + 40, from.1 - 30), Modifiers::default());
        let moved = knots(&e);
        assert!(e.side.knot == 2 && moved[2] != start[2] && moved[..2] == start[..2]);
        let now = at(&e, moved[2].at);
        assert!((now.0 - from.0 - 40).abs() <= 1 && (now.1 - from.1 + 30).abs() <= 1, "{from:?} {now:?}");
        e.step_history(true);
        assert_eq!(knots(&e), start);
        // Escape a medio arrastrar lo deja como estaba.
        e.event(Event::MouseDown { button: Button::Left, x: from.0, y: from.1, modifiers: Modifiers::default() });
        move_to(&mut e, (from.0 + 30, from.1));
        frame(&mut e);
        assert!(knots(&e) != start);
        press(&mut e, Key::Escape);
        e.event(Event::MouseUp { button: Button::Left, x: from.0, y: from.1 });
        assert_eq!(knots(&e), start);
        // Añadir, quitar y hacer esquina.
        press(&mut e, Key::Char('E'));
        assert_eq!((knots(&e).len(), e.side.knot), (5, 3));
        press(&mut e, Key::Char('X'));
        assert_eq!(knots(&e).len(), 4);
        frame(&mut e);
        tap(&mut e, "Hace esquina", 0);
        assert!(knots(&e)[e.side.knot as usize].sharp == 1);
        tap(&mut e, "Todo suave", 0);
        assert!(knots(&e).iter().all(|k| k.sharp == 0));
        tap(&mut e, "Cinta", 1); // el primero es el de añadir
        assert_eq!(own(&e).curve().unwrap().0.kind, 1);
        // La cámara la recorre entera.
        tap(&mut e, "Llevar la cámara", 0);
        assert!(e.document.scene.timeline.camera.frames().count() > 10 && e.strip.open);
        // Modelada a mano deja de serlo.
        press(&mut e, Key::Escape);
        assert!(e.side.knot == u32::MAX && e.document.selection() == Some(id));
    }

    #[test]
    fn materials_and_light_get_keys_from_the_panel() {
        let mut e = editor();
        e.side.width = 20.0;
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        e.side.tab = panels::Tab::Material;
        frame(&mut e);
        tap(&mut e, "Clave del material", 0);
        e.go_to(10);
        let old = e.document.scene.get(id).unwrap().material;
        let new = edilpir_scene::Material { emission: 5.0, ..old };
        e.document.scene.get_mut(id).unwrap().paint(new, 10);
        e.go_to(5);
        let seen = e.document.scene.get(id).unwrap().material.emission;
        assert!((seen - 2.5).abs() < 1e-4, "{seen}");
        frame(&mut e);
        // En la tira se ven las dos, y se mueven.
        assert!(e.shift_keys(false, 10, 20) && e.document.scene.get(id).unwrap().has_key(20));
        tap(&mut e, "Quitar todas", 0);
        assert!(!e.document.scene.is_animated());
        e.document.select(None);
        e.side.tab = panels::Tab::World;
        frame(&mut e);
        tap(&mut e, "Clave de luz y cámara", 0);
        assert!(e.document.scene.timeline.weather.has(5) && e.shift_keys(false, 5, 8));
        assert!(e.document.scene.timeline.weather.has(8));
    }

    #[test]
    fn material_and_light_keys_are_shaped_as_curves() {
        let mut e = editor();
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        e.document.scene.get_mut(id).unwrap().key_material(0);
        let hot = edilpir_scene::Material { emission: 4.0, ..e.document.scene.get(id).unwrap().material };
        e.document.scene.get_mut(id).unwrap().paint(hot, 50);
        (e.strip.open, e.strip.panel.graph.open) = (true, true);
        e.go_to(50);
        frame(&mut e);
        tap(&mut e, "Emisión", 0);
        // La clave está arriba, bajo el margen del 15 %, y se baja a la mitad.
        let top = 800 - 24 - timeline::height(&e.font, 4, true, false, &e.document.scene.timeline) + timeline::height(&e.font, 4, false, false, &e.document.scene.timeline) + 25 + 4;
        let (left, wide) = (e.area.x + 17 * 4, e.area.w - 17 * 4 - 12);
        let at = |f: i32, v: f32| (left + (f as f32 / 100.0 * wide as f32).round() as i32, (top as f32 + (4.6 - v) / 5.2 * 170.0).round() as i32);
        click_at(&mut e, at(50, 4.0).0, at(50, 4.0).1);
        drag_from(&mut e, at(50, 4.0), at(60, 2.0));
        let o = e.document.scene.get(id).unwrap();
        assert!(o.has_key(60) && !o.has_key(50) && (o.tints.at(60.0).unwrap()[5] - 2.0).abs() < 0.06);
        // Con las dos cosas se elige cuál se ve.
        e.document.scene.get_mut(id).unwrap().set_key(0);
        frame(&mut e);
        assert_eq!(e.curve().2, 2);
        tap(&mut e, "Material", 0);
        assert_eq!(e.curve().2, 3);
        // Y la luz, sin nada elegido. El paso también es el suyo.
        e.document.select(None);
        e.document.scene.key_world(0);
        e.go_to(0);
        frame(&mut e);
        assert_eq!(e.curve().2, 4);
        tap(&mut e, "Desenfoque", 0);
        tap(&mut e, "Lineal", 0);
        assert_eq!(e.document.scene.timeline.weather.ease_at(0), Some((0, edilpir_scene::Ease::Linear)));
    }

    #[test]
    fn the_finish_is_seen_in_the_working_view_but_not_while_modeling() {
        let mut e = editor();
        e.document.select(Some(e.document.scene.objects[0].id));
        let gray = |e: &mut Editor| {
            frame(e);
            e.view.pixels().iter().all(|p| (p & 255).abs_diff(p >> 16 & 255) <= 1)
        };
        assert!(!gray(&mut e));
        e.document.scene.world.lens.saturation = -1.0;
        assert!(gray(&mut e));
        press(&mut e, Key::Tab);
        assert!(!gray(&mut e));
    }

    #[test]
    fn composition_nodes_are_keyed_and_show_clips_and_objects() {
        let mut e = editor();
        e.side.width = 14.0;
        let id = e.document.scene.objects[0].id;
        e.document.scene.add_clip(edilpir_scene::Clip::card([1.0, 0.0, 0.0], 0, 50)).unwrap();
        e.document.scene.timeline.clips[0].blend = 4;
        press(&mut e, Key::Char('N'));
        frame(&mut e);
        tap(&mut e, "De la imagen", 0);
        let light = |e: &mut Editor| {
            frame(e);
            e.view.pixels().iter().map(|p| (p >> 8 & 255) as u64).sum::<u64>() / e.view.pixels().len() as u64
        };
        let values = |e: &Editor, op: u32| e.document.scene.timeline.steps_at(e.now() as f32).iter().find(|n| n.op == op).unwrap().values;
        // «Tono», con una clave ahora y otra después, al cambiarlo.
        let plain = light(&mut e);
        tap(&mut e, "Tono", 0);
        tap(&mut e, "Clave del nodo", 0);
        assert!(e.document.scene.timeline.has_moves());
        e.go_to(20);
        frame(&mut e);
        let at = find(&mut e, "Exposición", 0);
        move_to(&mut e, at);
        e.event(Event::MouseDown { button: Button::Left, x: at.0, y: at.1, modifiers: Modifiers::default() });
        frame(&mut e);
        move_to(&mut e, (at.0 - 100, at.1));
        frame(&mut e);
        e.event(Event::MouseUp { button: Button::Left, x: at.0 - 100, y: at.1 });
        frame(&mut e);
        let now = values(&e, 5)[0];
        assert!(now < -1.0, "{now}");
        let dark = light(&mut e);
        e.go_to(10);
        let middle = values(&e, 5)[0];
        assert!((middle - now / 2.0).abs() < 1e-3, "{middle} {now}");
        let half = light(&mut e);
        assert!(dark < half && half < plain, "{dark} {half} {plain}");
        tap(&mut e, "Clave siguiente", 0);
        assert_eq!(e.now(), 20);
        tap(&mut e, "Clave anterior", 0);
        assert_eq!(e.now(), 0);
        // Al añadir y quitar otros, cada uno sigue con las suyas.
        tap(&mut e, "Mosaico", 0);
        let moves = |e: &Editor| {
            let t = &e.document.scene.timeline;
            t.steps().iter().zip(t.moves()).filter(|(_, m)| !m.is_empty()).map(|(n, _)| n.op).collect::<Vec<_>>()
        };
        assert_eq!(moves(&e), [5]);
        tap(&mut e, "Clave del nodo", 0);
        e.go_to(20);
        tap(&mut e, "Clave del nodo", 0);
        assert!(moves(&e).is_empty());
        e.step_history(true);
        assert_eq!(moves(&e), [5]);
        tap(&mut e, "Quitar todos los nodos", 0);
        assert!(!e.document.scene.timeline.has_moves());

        // Lo del montaje solo está en su nodo, y el objeto elegido, en el suyo.
        e.go_to(0);
        frame(&mut e);
        tap(&mut e, "Montaje", 0);
        tap(&mut e, "Elegir...", 0);
        assert_eq!(values(&e, 19)[0], 1.0);
        e.document.select(Some(id));
        tap(&mut e, "Un objeto", 0);
        tap(&mut e, "Usar el elegido", 0);
        assert_eq!(values(&e, 20)[0], id.0 as f32 + 1.0);
        frame(&mut e);
        // La silueta en rojo, sobre la escena.
        let mut steps = e.document.scene.timeline.steps().to_vec();
        let at = |op: u32| steps.iter().position(|n| n.op == op).unwrap() as u32;
        let (scene, clip, object) = (at(1), at(19), at(20));
        let mut mix = steps[0];
        (mix.op, mix.mode, mix.links) = (8, 0, [scene, clip, object, u32::MAX, u32::MAX, u32::MAX]);
        let last = steps.pop().unwrap();
        steps.push(mix);
        steps.push(edilpir_scene::Node { links: [3, u32::MAX, u32::MAX, u32::MAX, u32::MAX, u32::MAX], ..last });
        e.document.scene.timeline.set_steps(&steps).unwrap();
        let reds = |e: &mut Editor| {
            frame(e);
            e.view.pixels().iter().filter(|p| **p >> 16 & 255 > 250 && **p & 0xFFFF == 0).count()
        };
        let red = reds(&mut e);
        assert!(red > 500 && red < e.view.pixels().len() / 2, "{red} de {}", e.view.pixels().len());
        // En el render, lo mismo.
        e.is_live = true;
        for _ in 0..400 {
            frame(&mut e);
            if e.live.passes() >= 2 {
                break;
            }
        }
        let live = reds(&mut e);
        assert!(live.abs_diff(red) < red / 20, "{live} {red}");
        e.go_to(60);
        assert_eq!(reds(&mut e), 0);
    }

    #[test]
    fn the_composition_changes_the_view_and_the_render_without_starting_over() {
        let mut e = editor();
        e.side.width = 14.0;
        let light = |e: &Editor| e.view.pixels().iter().map(|p| (p >> 8 & 255) as u64).sum::<u64>() / e.view.pixels().len() as u64;
        let ops = |e: &Editor| e.document.scene.timeline.steps().iter().map(|n| n.op).collect::<Vec<_>>();
        // No hace falta tener nada elegido, y se cambia de una lista a la otra.
        press(&mut e, Key::Char('N'));
        frame(&mut e);
        tap(&mut e, "De la imagen", 0);
        assert_eq!(e.graph.shown(), 2);
        frame(&mut e);
        let before = light(&e);
        tap(&mut e, "Noche", 0);
        frame(&mut e);
        assert_eq!(ops(&e), [1, 5, 14, 17, 0]);
        assert!(light(&e) < before * 2 / 3, "{} {before}", light(&e));
        e.step_history(true);
        frame(&mut e);
        assert!(ops(&e).is_empty() && light(&e) == before);
        // Lo que cambia la imagen entra en el camino; una máscara, no.
        tap(&mut e, "Mosaico", 0);
        tap(&mut e, "Tono", 0);
        tap(&mut e, "Contornos", 0);
        let steps = e.document.scene.timeline.steps().to_vec();
        assert_eq!(ops(&e), [1, 16, 5, 15, 0]);
        assert_eq!([steps[1].links[0], steps[2].links[0], steps[3].links[0], steps[4].links[0]], [0, 1, 2, 2]);
        // Al modelar se ven los colores tal cual.
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        tap(&mut e, "Noche", 0);
        press(&mut e, Key::Tab);
        frame(&mut e);
        assert!(light(&e) > before * 2 / 3);
        press(&mut e, Key::Tab);
        // En el render se hace con lo que ya hay.
        e.is_live = true;
        for _ in 0..400 {
            frame(&mut e);
            if e.live.passes() >= 4 {
                break;
            }
        }
        let (passes, dark) = (e.live.passes(), light(&e));
        assert!(passes >= 4);
        e.document.scene.timeline.set_steps(&[]).unwrap();
        frame(&mut e);
        assert!(e.live.passes() >= passes && light(&e) > dark * 3 / 2, "{dark} {}", light(&e));
        // Con la tecla se vuelve a los del material, y otra vez los cierra.
        press(&mut e, Key::Char('N'));
        assert_eq!(e.graph.shown(), 1);
        press(&mut e, Key::Char('N'));
        assert_eq!(e.graph.shown(), 0);
    }

    #[test]
    fn a_block_of_water_falls_and_takes_the_look_of_water() {
        let mut e = editor();
        e.side.width = 20.0;
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        tap(&mut e, "Física", 0);
        tap(&mut e, "Líquido", 0);
        let own = |e: &Editor| e.document.scene.share(id).unwrap();
        assert_eq!(own(&e).physics.kind, PhysicsKind::Liquid);
        tap(&mut e, "Material de agua", 0);
        assert!(own(&e).material.glass > 0.5 && own(&e).material.roughness < 0.1);
        // Gotas gordas: basta con ver que cambia de forma y que al volver es la de antes.
        e.document.scene.get_mut(id).unwrap().physics.gap = 0.15;
        let solid = own(&e).mesh.clone();
        e.toggle_playback();
        let shown = |e: &mut Editor| e.display().objects[0].mesh.clone();
        for _ in 0..600 {
            frame(&mut e);
            if e.now() > 6 {
                break;
            }
        }
        assert!(e.now() > 6 && !Arc::ptr_eq(&shown(&mut e), &solid));
        e.toggle_playback();
        e.go_to(0);
        frame(&mut e);
        assert!(own(&e).mesh == solid);
    }

    #[test]
    fn sounds_are_added_moved_and_removed_in_the_timeline() {
        let mut e = editor();
        let folder = std::env::temp_dir().join(format!("edilpir-sonidos-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let path = folder.join("Golpe.wav");
        // Un segundo a 8000, un canal de 16 bits.
        let mut wav = Vec::from(*b"RIFF\0\0\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0");
        [8000u32, 16000, 2 | 16 << 16].iter().for_each(|v| wav.extend(v.to_le_bytes()));
        wav.extend(b"data\x80\x3e\0\0");
        wav.extend((0..8000).flat_map(|i| (i as i16).to_le_bytes()));
        std::fs::write(&path, wav).unwrap();
        e.go_to(20);
        let before = timeline::height(&e.font, 4, false, false, &e.document.scene.timeline);
        e.event(Event::FileDropped(path));
        std::fs::write(folder.join("Mal.wav"), b"RIFF").unwrap();
        e.add_sound(&folder.join("Mal.wav"));
        assert!(e.message.contains("Mal.wav"));
        std::fs::remove_dir_all(&folder).unwrap();
        let sound = |e: &Editor| e.document.scene.timeline.sounds[0].clone();
        assert!(sound(&e).name() == "Golpe" && sound(&e).start == 20 && e.strip.open);
        assert!(timeline::height(&e.font, 4, false, false, &e.document.scene.timeline) > before);
        frame(&mut e);
        // La fila de sonidos es la última antes de la barra de estado.
        let (left, wide) = (e.area.x + 17 * 4, e.area.w - 17 * 4 - 12);
        let last = e.document.scene.timeline.end as f32;
        let at = |f: f32| left + (f / last * wide as f32) as i32;
        let y = 800 - 24 - 17;
        drag_from(&mut e, (at(25.0), y), (at(45.0), y));
        assert!(sound(&e).start.abs_diff(40) <= 1, "{}", sound(&e).start);
        e.step_history(true);
        assert_eq!(sound(&e).start, 20);
        let place = find(&mut e, "Volumen", 0);
        drag_with(&mut e, place, (place.0 + 30, place.1), Modifiers::default());
        assert!(sound(&e).volume > 1.0);
        // Del borde derecho se recorta el final, y del izquierdo, el comienzo sin mover el resto.
        drag_from(&mut e, (at(44.0) - 2, y), (at(38.0) - 2, y));
        assert!((sound(&e).length() - 18.0 / 24.0).abs() < 0.05, "{}", sound(&e).length());
        drag_from(&mut e, (at(20.0) + 2, y), (at(26.0) + 2, y));
        assert!(sound(&e).start.abs_diff(26) <= 1 && (sound(&e).skip - 0.25).abs() < 0.05, "{:?}", sound(&e).start);
        assert!((sound(&e).length() - 0.5).abs() < 0.05);
        // Partir, donde está el fotograma actual.
        e.go_to(5);
        tap(&mut e, "Partir aquí", 0);
        assert!(e.message.contains("partido") && e.document.scene.timeline.sounds[1].is_empty());
        e.go_to(32);
        tap(&mut e, "Partir aquí", 0);
        let second = &e.document.scene.timeline.sounds[1];
        assert!(second.start == 32 && (second.length() + sound(&e).length() - 0.5).abs() < 0.05);
        // Al deshacer vuelve entero, y se elige otra vez.
        e.step_history(true);
        frame(&mut e);
        click(&mut e, (at(30.0), y));
        let place = find(&mut e, "Sube en (s)", 0);
        drag_with(&mut e, place, (place.0 + 30, place.1), Modifiers::default());
        assert!(sound(&e).rise > 0.1);
        tap(&mut e, "Quitar sonido", 0);
        assert!(!e.document.scene.timeline.has_sound());
        e.step_history(true);
        assert!(e.document.scene.timeline.has_sound());
    }

    #[test]
    fn hair_is_combed_with_a_brush_mirrored_and_undone() {
        let mut e = editor();
        e.side.width = 20.0;
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        // Sin pelo, se le pone al empezar.
        press(&mut e, Key::Char('P'));
        frame(&mut e);
        let own = |e: &Editor| e.document.scene.share(id).unwrap();
        assert!(e.combing.is_some() && own(&e).hair().is_some() && !own(&e).is_combed());
        // Mientras se peina se ve el pelo.
        assert_eq!(e.display().objects.len(), e.document.scene.objects.len() + 1);
        let hair = |e: &mut Editor| e.display().objects.last().unwrap().mesh.clone();
        let (before, c) = (hair(&mut e), center(&e));
        drag_with(&mut e, c, (c.0 + 60, c.1), Modifiers::default());
        assert!(own(&e).is_combed() && !Arc::ptr_eq(&before, &hair(&mut e)));
        let combed = own(&e);
        // Cada trazo es un paso, y los que no tocan nada no cuentan.
        for (key, held) in [('2', Modifiers::default()), ('3', Modifiers { ctrl: true, shift: false }), ('1', Modifiers { ctrl: false, shift: true })] {
            press(&mut e, Key::Char(key));
            let was = own(&e);
            drag_with(&mut e, c, (c.0 + 30, c.1 + 10), held);
            assert!(own(&e) != was, "{key}");
            e.step_history(true);
            assert!(own(&e) == was, "{key}");
        }
        e.event(Event::MouseDown { button: Button::Left, x: c.0, y: c.1, modifiers: Modifiers::default() });
        move_to(&mut e, (c.0 - 50, c.1));
        frame(&mut e);
        assert!(own(&e) != combed);
        press(&mut e, Key::Escape);
        assert!(own(&e) == combed && e.combing.is_some());
        e.event(Event::MouseUp { button: Button::Left, x: c.0, y: c.1 });
        tap(&mut e, "Quitar lo peinado", 0);
        assert!(!own(&e).is_combed());
        e.step_history(true);
        assert!(own(&e) == combed);
        tap(&mut e, "Terminar", 0);
        assert!(e.combing.is_none());
        // Cambiar de modo también sale de este.
        press(&mut e, Key::Char('P'));
        assert!(e.combing.is_some());
        tap(&mut e, "Escultura", 0);
        assert!(e.combing.is_none() && e.sculpt.is_some());
    }

    #[test]
    fn particles_are_added_changed_played_and_undone() {
        let mut e = editor();
        e.side.width = 20.0;
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        let swarm = |e: &Editor| e.document.scene.get(id).unwrap().swarm().copied();
        let count = e.document.scene.objects.len();
        tap(&mut e, "Partículas", 0);
        tap(&mut e, "Echar partículas", 0);
        assert_eq!(e.display().objects.len(), count + 1);
        let first = swarm(&e).unwrap();
        // Van avanzando con la animación.
        let mesh = |e: &mut Editor| e.display().objects.last().unwrap().mesh.clone();
        let start = mesh(&mut e);
        assert!(Arc::ptr_eq(&start, &mesh(&mut e)));
        e.go_to(10);
        assert!(!Arc::ptr_eq(&start, &mesh(&mut e)));
        e.go_to(0);
        assert_eq!(start.positions(), mesh(&mut e).positions());
        tap(&mut e, "Nieve", 0);
        assert!(swarm(&e).unwrap().is_alone() && e.display().objects[0].hidden && !e.document.scene.objects[0].hidden);
        e.step_history(true);
        assert_eq!(swarm(&e), Some(first));
        let at = find(&mut e, "Remolino", 0);
        drag_with(&mut e, at, (at.0 + 30, at.1), Modifiers::default());
        assert!(swarm(&e).unwrap().swirl > 0.0);
        // Con otro objeto elegido, son copias de él.
        tap(&mut e, "Objeto", 1);
        assert!(e.message.contains("Mayús") && swarm(&e).unwrap().piece().is_none());
        let other = e.document.scene.duplicate(id).unwrap();
        e.document.scene.get_mut(other).unwrap().set_swarm(None);
        e.document.select_all([other, id]);
        tap(&mut e, "Objeto", 1);
        assert_eq!(swarm(&e).unwrap().piece(), Some(other.0));
        tap(&mut e, "Quitar las partículas", 0);
        assert!(swarm(&e).is_none() && e.display().objects.len() == count + 1);
    }

    #[test]
    fn the_live_render_returns_to_a_window_that_changed_size_meanwhile() {
        let mut e = editor();
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        press(&mut e, Key::Char('V'));
        let start = Instant::now();
        // Tan grande que en un fotograma no da tiempo a acabar una pasada.
        let large = (3600, 2400);
        while e.live.view.is_none() && start.elapsed() < Duration::from_secs(20) {
            e.draw(large.0, large.1, 1.0);
        }
        assert!(e.live.view.is_some() && e.live.passes() == 0);
        // Mientras se edita no hay render, y la imagen cambia de tamaño y vuelve.
        press(&mut e, Key::Tab);
        e.draw(700, 500, 1.0);
        press(&mut e, Key::Tab);
        e.draw(large.0, large.1, 1.0);
        assert_eq!(e.view.width(), e.area.w as usize);
    }

    #[test]
    fn meshes_are_reduced_and_rebuilt_from_the_panel() {
        let mut e = editor();
        e.side.width = 20.0;
        let id = e.document.scene.objects[0].id;
        let other = e.document.scene.duplicate(id).unwrap();
        let fine = Arc::new(sphere(1.0, 64, 32));
        for id in [id, other] {
            e.document.scene.get_mut(id).unwrap().replace_mesh(fine.clone()).unwrap();
        }
        e.document.select_all([id, other]);
        tap(&mut e, "Modificadores", 0);
        // Sin lo de arriba, para que quepa.
        for name in ["sección Torcer, afinar y doblar", "sección Repetición", "sección Relieve"] {
            tap(&mut e, name, 0);
        }
        e.side.keep = 25;
        tap(&mut e, "Reducir", 0);
        let count = |e: &Editor, id| e.document.scene.get(id).unwrap().base().triangles().len();
        assert_eq!(count(&e, id), fine.triangles().len() / 4, "{}", e.message);
        // Los que compartían malla la siguen compartiendo.
        let base = |e: &Editor, id| e.document.scene.get(id).unwrap().base().clone();
        assert!(Arc::ptr_eq(&base(&e, id), &base(&e, other)));
        tap(&mut e, "Malla nueva", 0);
        assert!(count(&e, id) > 5000 && e.message.starts_with("Rehecho"), "{}", e.message);
        e.step_history(true);
        e.step_history(true);
        assert!(Arc::ptr_eq(&base(&e, id), &fine));
        // Lo que tiene agujeros se tapa, y las UV se quedan.
        let mut open = EditMesh::from(&cube(1.0));
        open.delete_faces(&HashSet::from([0]));
        open.uvs = vec![[0.5; 2]; open.faces.corners().len()];
        e.document.scene.get_mut(other).unwrap().replace_mesh(Arc::new(open.to_mesh().unwrap())).unwrap();
        tap(&mut e, "Malla nueva", 0);
        let made = EditMesh::from(&*base(&e, other));
        assert_closed(&made);
        assert!(made.has_uvs() && made.uvs.iter().flatten().all(|x| (x - 0.5).abs() < 1e-5), "{}", e.message);
        e.step_history(true);
        // Con algo que no se puede, no cambia ninguno.
        e.document.scene.get_mut(other).unwrap().replace_mesh(Arc::new(plane(1.0))).unwrap();
        let before = e.document.scene.clone();
        tap(&mut e, "Malla nueva", 0);
        assert!(e.document.scene == before && e.message.contains("volumen"), "{}", e.message);
    }

    /// En edición, un toro de 24 por 12 cuadrados.
    fn editing_torus(mode: char) -> Editor {
        let mut e = editor();
        let id = e.document.scene.objects[0].id;
        e.document.scene.get_mut(id).unwrap().replace_mesh(Arc::new(torus(1.0, 0.4, 24, 12))).unwrap();
        e.document.select(Some(id));
        press(&mut e, Key::Char('F'));
        press(&mut e, Key::Tab);
        press(&mut e, Key::Char(mode));
        for _ in 0..40 {
            frame(&mut e);
            std::thread::sleep(Duration::from_millis(6));
        }
        e
    }

    fn with_ctrl(e: &mut Editor, key: char) {
        e.event(Event::Key(Key::Char(key), Modifiers { ctrl: true, shift: false }));
    }

    /// Dos clics seguidos en el mismo sitio.
    fn double_click(e: &mut Editor, (x, y): (i32, i32), ctrl: bool) {
        let modifiers = Modifiers { ctrl, shift: false };
        e.last_press = None;
        for _ in 0..2 {
            e.event(Event::MouseMove { x, y, modifiers });
            e.event(Event::MouseDown { button: Button::Left, x, y, modifiers });
            e.event(Event::MouseUp { button: Button::Left, x, y });
        }
        frame(e);
    }

    #[test]
    fn the_selection_follows_loops_rings_and_neighbours() {
        let mut e = editing_torus('2');
        // La arista que más cerca mira a la cámara.
        let eye = e.orbit.camera().eye;
        let middle = |e: &Editor, [a, b]: Edge| (state(e).mesh.positions[a as usize] + state(e).mesh.positions[b as usize]) * 0.5;
        let near = state(&e).mesh.edges().into_iter().min_by(|&a, &b| (middle(&e, a) - eye).length().total_cmp(&(middle(&e, b) - eye).length())).unwrap();
        let at = on_screen(&e, middle(&e, near));
        double_click(&mut e, at, false);
        let looped = state(&e).edges().len();
        double_click(&mut e, at, true);
        let ring = state(&e).edges().len();
        assert!((looped, ring) == (24, 12) || (looped, ring) == (12, 24), "{looped} {ring}");
        assert!(state(&e).edges().contains(&near) && e.modal.is_none());
        // Entre caras, la tira.
        press(&mut e, Key::Char('3'));
        double_click(&mut e, at, false);
        let strip = state(&e).faces().len();
        assert_eq!(strip, ring);
        with_ctrl(&mut e, '+');
        assert_eq!(state(&e).faces().len(), strip * 3);
        with_ctrl(&mut e, '-');
        assert_eq!(state(&e).faces().len(), strip);
        with_ctrl(&mut e, 'I');
        assert_eq!(state(&e).faces().len(), 288 - strip);
        e.edit.as_mut().unwrap().select_faces(&[7]);
        with_ctrl(&mut e, 'L');
        assert_eq!(state(&e).faces().len(), 288);
        // Sin nada elegido no hay por dónde seguir, y se dice.
        press(&mut e, Key::Escape);
        tap(&mut e, "Bucle", 0);
        assert!(state(&e).is_empty() && e.message.contains("arista"), "{}", e.message);
        // Nada de esto cambia la malla.
        assert!(!e.document.undo());
    }

    #[test]
    fn soft_influence_follows_the_wheel_and_can_be_cancelled() {
        let mut e = editing_torus('1');
        let before = state(&e).mesh.clone();
        e.edit.as_mut().unwrap().select_vertex(Some(0));
        press(&mut e, Key::Char('O'));
        press(&mut e, Key::Char('G'));
        write(&mut e, "Y1");
        frame(&mut e);
        let heights = |e: &Editor| -> Vec<f32> {
            state(e).mesh.positions.iter().zip(&before.positions).map(|(p, q)| p.y - q.y).collect()
        };
        let moved = |e: &Editor| heights(e).iter().filter(|d| d.abs() > 1e-5).count();
        let few = moved(&e);
        assert!(few > 5 && few < 288 && (heights(&e)[0] - 1.0).abs() < 1e-5, "{few}");
        // Ninguno se mueve más que el elegido.
        assert!(heights(&e).iter().all(|&d| (-1e-5..1.00001).contains(&d)));
        (0..3).for_each(|_| _ = e.event(Event::Wheel(1.0, Modifiers::default())));
        let many = moved(&e);
        assert!(many > few, "{few} {many}");
        // Al encoger, lo que queda fuera vuelve a su sitio.
        (0..60).for_each(|_| _ = e.event(Event::Wheel(-1.0, Modifiers::default())));
        assert_eq!(moved(&e), 1);
        press(&mut e, Key::Escape);
        assert!(state(&e).mesh == before && !e.document.undo());
        // Sin influencia, como siempre.
        press(&mut e, Key::Char('O'));
        press(&mut e, Key::Char('G'));
        write(&mut e, "Y1");
        press(&mut e, Key::Enter);
        assert_eq!(moved(&e), 1);
    }

    #[test]
    fn faces_are_relaxed_turned_and_separated() {
        let mut e = editing_torus('3');
        let volume = |e: &Editor| -> f32 {
            let mesh = e.document.scene.objects[0].base();
            let p = mesh.positions();
            mesh.triangles().iter().map(|t| p[t[0] as usize].dot(p[t[1] as usize].cross(p[t[2] as usize])) / 6.0).sum()
        };
        let whole = volume(&e);
        // Un vértice fuera de sitio vuelve con los demás.
        let edit = e.edit.as_mut().unwrap();
        let was = edit.mesh.positions[30];
        let id = edit.id;
        let bad = edit.place([(30, was + vec3(0.0, 0.4, 0.0))].into_iter()).unwrap();
        e.set_object_mesh(id, bad);
        press(&mut e, Key::Char('T'));
        assert!((state(&e).mesh.positions[30] - was).length() < 0.15 && (volume(&e) - whole).abs() < whole * 0.05);
        // Dar la vuelta a unas caras, y arreglarlas todas.
        e.edit.as_mut().unwrap().select_faces(&[1, 2, 3, 40]);
        tap(&mut e, "Dar la vuelta", 0);
        assert_eq!(state(&e).faces(), [1, 2, 3, 40]);
        assert!(volume(&e) < whole * 0.99);
        tap(&mut e, "Caras hacia fuera", 0);
        assert!(e.message.starts_with("4 caras"), "{}", e.message);
        assert_closed(&state(&e).mesh);
        tap(&mut e, "Caras hacia fuera", 0);
        assert!(e.message.contains("ya"), "{}", e.message);
        // Separar.
        press(&mut e, Key::Char('P'));
        assert_eq!(e.document.scene.objects.len(), 2);
        assert!(state(&e).mesh.faces.len() == 284 && state(&e).is_empty());
        assert_eq!(e.document.scene.objects[1].base().face_count(), 4);
        press(&mut e, Key::Char('A'));
        press(&mut e, Key::Char('P'));
        assert!(e.document.scene.objects.len() == 2 && e.message.contains("no todas"));
        e.step_history(true);
        frame(&mut e);
        assert!(e.document.scene.objects.len() == 1 && state(&e).mesh.faces.len() == 288);
    }

    #[test]
    fn objects_drop_onto_what_is_below_and_wrap_around_others() {
        let mut e = editor();
        let ground = e.document.scene.objects[0].id;
        e.document.scene.get_mut(ground).unwrap().transform.position = vec3(0.0, 0.5, 0.0);
        let mut put = |name: &str, mesh: Mesh, at: Vec3| {
            let o = e.document.scene.add(name, Arc::new(mesh), false);
            o.transform.position = at;
            o.id
        };
        let (low, high) = (put("a", cube(0.5), vec3(0.3, 3.0, 0.0)), put("b", sphere(0.25, 48, 24), vec3(0.3, 5.0, 0.0)));
        let child = put("c", cube(0.2), vec3(0.3, 2.6, 0.0));
        let beside = put("d", cube(1.0), vec3(8.0, -3.0, 0.0));
        assert!(e.document.scene.set_parent(child, Some(low)));
        e.document.select_all([high, low, beside]);
        press(&mut e, Key::End);
        let y = |e: &Editor, id| e.document.scene.get(id).unwrap().transform.position.y;
        // El hijo asoma por debajo de su padre, y es el que toca.
        assert!((y(&e, child) - 1.1).abs() < 1e-3 && (y(&e, low) - 1.5).abs() < 1e-3, "{} {}", y(&e, child), y(&e, low));
        assert!((y(&e, high) - 2.0).abs() < 2e-3, "{}", y(&e, high));
        assert!((y(&e, beside) - 0.5).abs() < 1e-3, "{}", y(&e, beside));
        press(&mut e, Key::End);
        assert!(e.message.contains("ya estaba") || e.message.contains("Ya estaba"), "{}", e.message);
        assert!(e.document.undo() && !e.document.undo());

        // Ceñir una esfera grande a un cubo.
        let shell = e.document.scene.add("funda", Arc::new(sphere(1.5, 32, 16)), true).id;
        e.document.scene.get_mut(shell).unwrap().transform.position = vec3(0.1, 0.5, 0.0);
        e.document.select_all([shell]);
        e.obey(panels::Act { order: panels::Order::Fit, value: 0 });
        assert!(e.message.starts_with("Elige"));
        e.document.toggle(ground);
        e.obey(panels::Act { order: panels::Order::Fit, value: 0 });
        let object = e.document.scene.get(shell).unwrap();
        let to_world = object.transform.matrix();
        for &p in object.base().positions() {
            let p = to_world.point(p) - vec3(0.0, 0.5, 0.0);
            assert!((p.x.abs().max(p.y.abs()).max(p.z.abs()) - 0.505).abs() < 0.002, "{p:?}");
        }
    }

    #[test]
    fn a_bridge_goes_through_a_cube_and_every_shape_can_be_added() {
        let mut e = editor();
        let id = e.document.scene.objects[0].id;
        e.document.scene.get_mut(id).unwrap().replace_mesh(Arc::new(cube(1.0))).unwrap();
        e.document.select(Some(id));
        press(&mut e, Key::Tab);
        press(&mut e, Key::Char('3'));
        e.edit.as_mut().unwrap().select_faces(&[0, 1]);
        press(&mut e, Key::Char('J'));
        // Las cuatro paredes de fuera y las cuatro del agujero.
        let edit = e.edit.as_ref().unwrap();
        assert!(edit.mesh.faces.len() == 8 && edit.faces().len() == 4, "{}", e.message);
        // Una cara sola no tiene enfrente a nadie.
        e.edit.as_mut().unwrap().select_faces(&[0]);
        press(&mut e, Key::Char('J'));
        assert!(e.message.contains("dos bordes"), "{}", e.message);
        press(&mut e, Key::Tab);
        for (i, shape) in panels::SHAPES.iter().enumerate() {
            let before = e.document.scene.objects.len();
            e.obey(panels::Act { order: panels::Order::Shape, value: i as u32 });
            assert_eq!(e.document.scene.objects.len(), before + 1);
            let new = e.document.scene.objects.last().unwrap();
            assert!(new.name.starts_with(shape.0), "{}", new.name);
            // Descansa en el suelo, con el margen de las caras planas que hacen de curvas.
            let low = new.transform.matrix().point(new.base().bounds().unwrap().0).y;
            assert!(low.abs() < 0.01, "{}: {low}", shape.0);
        }
    }

    #[test]
    fn objects_break_into_pieces_that_hold_until_hit() {
        let mut e = editor();
        e.side.width = 20.0;
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        tap(&mut e, "Física", 0);
        for (name, kind) in [("Golpe", 1), ("Astillas", 2), ("Ladrillos", 3), ("Trozos", 0)] {
            tap(&mut e, name, 0);
            assert_eq!(e.side.breaking.kind as u32, kind, "{name}");
        }
        tap(&mut e, "Romper", 0);
        let count = e.document.scene.objects.len();
        assert!(count > 20 && e.document.selected().len() == count, "{}", e.message);
        assert!(e.document.scene.objects.iter().all(|o| o.physics.kind == PhysicsKind::Held));
        // Todos a la vez pasan a caer.
        tap(&mut e, "Rígido", 0);
        assert!(e.document.scene.objects.iter().all(|o| o.physics.kind == PhysicsKind::Solid));
        press(&mut e, Key::Char('Z'));
        e.step_history(true);
        e.step_history(true);
        assert!(e.document.scene.objects.len() == 1 && e.document.scene.get(id).is_some());
        // Un plano no tiene volumen.
        e.document.scene.get_mut(id).unwrap().replace_mesh(Arc::new(plane(1.0))).unwrap();
        let before = e.document.scene.clone();
        tap(&mut e, "Romper", 0);
        assert!(e.document.scene == before && e.message.contains("volumen"), "{}", e.message);
    }

    #[test]
    fn the_lens_is_set_from_the_panel_and_does_not_restart_the_render() {
        let mut e = editor();
        e.side.width = 20.0;
        tap(&mut e, "Mundo y cámara", 0);
        for name in ["sección Sol", "sección Cielo", "sección Fuerzas"] {
            tap(&mut e, name, 0);
        }
        tap(&mut e, "Cine", 0);
        let lens = e.document.scene.world.lens;
        assert!(lens.contrast > 0.0 && lens.bloom > 0.0 && lens.aperture == 0.0);
        e.document.scene.world.lens.aperture = 0.1;
        e.document.select(None);
        frame(&mut e);
        tap(&mut e, "A lo elegido", 0);
        assert!(e.message.contains("nítido") && e.document.scene.world.lens.focus == 0.0);
        e.document.select(Some(e.document.scene.objects[0].id));
        tap(&mut e, "A lo elegido", 0);
        let away = (Vec3::ZERO - e.orbit.camera().eye).length();
        assert!((e.document.scene.world.lens.focus - away).abs() < 0.2 * away);
        tap(&mut e, "Al centro", 0);
        assert_eq!(e.document.scene.world.lens.focus, 0.0);

        // Cambiar el acabado sigue con lo ya calculado; abrir el diafragma, no.
        e.is_live = true;
        for _ in 0..200 {
            frame(&mut e);
            if e.live.passes() >= 2 {
                break;
            }
        }
        let passes = e.live.passes();
        assert!(passes >= 2);
        e.document.scene.world.lens.exposure = 1.0;
        frame(&mut e);
        assert!(e.live.passes() >= passes);
        e.document.scene.world.lens.aperture = 0.2;
        frame(&mut e);
        assert!(e.live.passes() < passes);
    }

    #[test]
    fn clones_are_added_changed_and_become_objects() {
        let mut e = Editor::new(demo_scene());
        e.side.width = 20.0;
        let id = e.document.scene.objects[0].id;
        let count = e.document.scene.objects.len();
        e.document.select(Some(id));
        let clones = |e: &Editor| e.document.scene.get(id).unwrap().clones().copied();
        tap(&mut e, "Clones", 0);
        tap(&mut e, "Repetir", 0);
        assert_eq!(e.display().objects.len(), count + 25);
        // Un clic en una copia elige el original.
        let shown = e.display();
        assert_eq!(e.owner(&shown, count + 3), Some(id));
        let first = clones(&e).unwrap();
        for name in ["Muro", "Ola", "Hélice", "Nube", "Torre", "Corro"] {
            tap(&mut e, name, 0);
            let now = clones(&e).unwrap();
            assert!(now != first && e.display().objects.len() == count + now.total(), "{name}");
        }
        tap(&mut e, "Ola", 0);
        assert!(clones(&e).unwrap().is_alive());
        for name in ["sección Paso a paso", "sección Al azar", "sección Onda", "sección Aparición"] {
            tap(&mut e, name, 0);
        }
        // Sobre otro objeto, y con otro de campo.
        tap(&mut e, "Encima", 0);
        assert!(e.message.contains("Mayús") && clones(&e).unwrap().ground().is_none());
        let other = e.document.scene.objects[1].id;
        e.document.select_all([other, id]);
        tap(&mut e, "Encima", 0);
        tap(&mut e, "Usar otro objeto", 0);
        let now = clones(&e).unwrap();
        assert_eq!((now.ground(), now.field()), (Some(other.0), Some(other.0)));
        tap(&mut e, "Quitar el campo", 0);
        assert!(clones(&e).unwrap().field().is_none());
        tap(&mut e, "Reja", 0);
        e.document.select(Some(id));
        tap(&mut e, "Torre", 0);
        tap(&mut e, "Convertir en objetos", 0);
        assert!(e.document.scene.get(id).is_none() && e.document.selected().len() == 24);
        assert_eq!(e.document.scene.objects.len(), count - 1 + 24);
        e.step_history(true);
        assert_eq!(e.document.scene.objects.len(), count);
        tap(&mut e, "No repetir", 0);
        assert!(clones(&e).is_none());
    }

    #[test]
    fn texts_are_written_changed_and_copied() {
        if edilpir_platform::font_file().is_none() {
            return;
        }
        let mut e = editor();
        e.side.width = 20.0;
        let at = center(&e);
        e.shell.open(Menu::Add, at);
        tap(&mut e, "Texto", 1);
        let id = e.document.selection().unwrap();
        assert_eq!(e.shell.naming(), Some(id));
        let own = |e: &Editor| e.document.scene.share(id).unwrap();
        let before = own(&e);
        "Año 3".chars().for_each(|c| drop(e.event(Event::Text(c))));
        press(&mut e, Key::Enter);
        assert!(*own(&e).name == *"Año 3" && !Arc::ptr_eq(own(&e).base(), before.base()));
        let at = find(&mut e, "Grosor", 0);
        drag_with(&mut e, at, (at.0 + 40, at.1), Modifiers::default());
        assert!(own(&e).letters().unwrap().depth > before.letters().unwrap().depth);
        // La copia dice lo mismo, y al modelarlo a mano deja de ser un texto.
        let copy = e.document.scene.duplicate(id).unwrap();
        assert_eq!(*e.document.scene.get(copy).unwrap().name, *own(&e).name);
        // Con nada que dibujar, se queda como estaba.
        let old = own(&e);
        e.document.scene.get_mut(copy).unwrap().name = " ".into();
        let mut blank = e.document.scene.share(copy).unwrap();
        assert!(!e.write(Shared::make_mut(&mut blank), *old.letters().unwrap()));
        e.subdivide();
        assert!(own(&e).letters().is_none());
    }

    #[test]
    fn the_panel_changes_every_chosen_object_only_in_what_changes() {
        let mut e = Editor::new(demo_scene());
        e.side.width = 20.0;
        let ids: Vec<_> = e.document.scene.objects.iter().take(3).map(|o| o.id).collect();
        let all = |e: &Editor| ids.iter().map(|&id| e.document.scene.share(id).unwrap()).collect::<Vec<_>>();
        e.document.select_all(ids[..2].iter().copied());
        let before = all(&e);
        assert!(before[0].material.color != before[1].material.color);
        tap(&mut e, "Material", 0);
        let at = find(&mut e, "Rugosidad", 0);
        drag_with(&mut e, at, (at.0 + 25, at.1), Modifiers::default());
        let after = all(&e);
        assert_eq!(after[0].material.roughness, after[1].material.roughness);
        assert!((0..2).all(|i| after[i].material.color == before[i].material.color));
        assert!(after[1].material.roughness != before[1].material.roughness && after[2] == before[2]);
        e.step_history(true);
        assert!(all(&e) == before);
        tap(&mut e, "Física", 0);
        tap(&mut e, "Rígido", 0);
        assert!(all(&e)[..2].iter().all(|o| o.physics == all(&e)[1].physics && o.physics != before[0].physics));
    }

    #[test]
    fn material_nodes_are_added_linked_moved_and_undone() {
        let mut e = editor();
        let id = e.document.scene.objects[0].id;
        e.side.width = 14.0;
        let tall = e.area.h;
        press(&mut e, Key::Char('N'));
        frame(&mut e);
        assert!(e.area.h < tall);
        // Sin nada elegido no hay material.
        edilpir_ui::watch();
        frame(&mut e);
        assert!(edilpir_ui::spot("Ruido", 0).is_none());
        e.document.select(Some(id));
        let ops = |e: &Editor| e.document.scene.objects[0].nodes().iter().map(|n| n.op).collect::<Vec<_>>();
        let nodes = |e: &Editor| e.document.scene.objects[0].nodes().to_vec();
        tap(&mut e, "Ruido", 0);
        // El primero trae el resultado, y ya va conectado al color.
        assert_eq!(ops(&e), [4, 0]);
        assert_eq!(nodes(&e)[1].links[0], 0);
        // De su salida a la rugosidad.
        let wire = |e: &mut Editor, from: (&str, usize), to: (&str, usize)| {
            let (a, b) = (find(e, from.0, from.1), find(e, to.0, to.1));
            drag_from(e, a, b);
        };
        wire(&mut e, ("Sale Ruido", 0), ("Entra Rugosidad", 0));
        assert_eq!(nodes(&e)[1].links[..3], [0, 0, u32::MAX]);
        e.step_history(true);
        assert_eq!(nodes(&e)[1].links[..3], [0, u32::MAX, u32::MAX]);
        e.step_history(false);
        // Uno nuevo delante del que ya había: la lista se reordena sola.
        let head = find(&mut e, "Nodo Resultado", 0);
        drag_from(&mut e, head, (head.0 + 140, head.1));
        let head = find(&mut e, "Nodo Ruido", 0);
        drag_from(&mut e, head, (head.0 + 170, head.1));
        assert_eq!(e.side.width, 14.0);
        assert!((nodes(&e)[0].at[0] - (2.0 + 170.0 / 17.0)).abs() < 1.6);
        tap(&mut e, "Colocar", 0);
        // Nace encima del otro: se aparta.
        let head = find(&mut e, "Nodo Colocar", 0);
        drag_from(&mut e, head, (head.0 - 100, head.1));
        wire(&mut e, ("Sale Colocar", 0), ("Entra Lugar", 0));
        assert_eq!(ops(&e), [3, 4, 0]);
        assert_eq!((nodes(&e)[1].links[0], nodes(&e)[2].links[0]), (0, 1));
        // Un círculo no se puede hacer.
        let before = nodes(&e);
        wire(&mut e, ("Sale Ruido", 0), ("Entra Lugar", 0));
        assert_eq!(nodes(&e), before);
        // Tirando de la entrada se suelta el cable.
        let (from, away) = (find(&mut e, "Entra Rugosidad", 0), find(&mut e, "Quitar todos los nodos", 0));
        drag_from(&mut e, from, (away.0 + 200, away.1 + 10));
        assert_eq!(nodes(&e)[2].links[..2], [1, u32::MAX]);
        // Se guarda, y los controles cambian los valores en un solo paso.
        let scale = nodes(&e)[1].values[0];
        let at = find(&mut e, "Detalle", 0);
        drag_from(&mut e, at, (at.0 - 40, at.1));
        assert!(nodes(&e)[1].values[1] < 5.0 && nodes(&e)[1].values[0] == scale);
        e.step_history(true);
        assert_eq!(nodes(&e)[1].values[1], 5.0);
        tap(&mut e, "Quitar nodo", 0);
        assert_eq!(e.document.scene.objects[0].nodes().len(), 2);
        tap(&mut e, "Óxido", 0);
        assert_eq!(nodes(&e).len(), 9);
        tap(&mut e, "Quitar todos los nodos", 0);
        assert!(nodes(&e).is_empty());
        // La animación ocupa el mismo sitio.
        tap(&mut e, "Animación", 0);
        assert!(e.strip.open && !e.graph.open);
    }

    #[test]
    fn uvs_are_created_moved_scaled_and_undone() {
        let mut e = editing('3');
        let c = center(&e);
        click(&mut e, c);
        let face = state(&e).faces()[0];
        tap(&mut e, "Crear coordenadas UV", 0);
        let uvs = |e: &Editor| {
            let mesh = &state(e).mesh;
            (0..mesh.faces.len()).map(|f| mesh.face_uvs(f).to_vec()).collect::<Vec<_>>()
        };
        let middle = |uvs: &[[f32; 2]]| {
            [0, 1].map(|i| uvs.iter().map(|uv| uv[i]).sum::<f32>() / uvs.len() as f32)
        };
        let created = uvs(&e);
        assert_eq!(created.len(), 6);
        assert_eq!(middle(&created[face]), [0.5; 2]);
        assert!(e.document.scene.objects[0].material.mapped);

        // Un arrastre de un cuarto del cuadro mueve la cara y solo esa cara.
        let r = e.side.map.rect;
        let at = (r.x + r.w / 2, r.y + r.h / 2);
        drag_from(&mut e, at, (at.0 + r.w / 4, at.1 - r.h / 4));
        let moved = uvs(&e);
        let now = middle(&moved[face]);
        assert!((now[0] - 0.765).abs() < 0.01 && now[1] > 0.7, "{now:?}");
        assert!((0..6).all(|f| f == face || moved[f] == created[f]));
        assert!(e.document.undo());
        frame(&mut e);
        assert_eq!(uvs(&e), created);

        // La rueda cambia el tamaño alrededor del centro, sin tocar la vista.
        let view = e.orbit.camera();
        move_to(&mut e, at);
        e.event(Event::Wheel(1.0, Modifiers::default()));
        frame(&mut e);
        let bigger = uvs(&e);
        let width = |uvs: &[[f32; 2]]| uvs.iter().map(|uv| uv[0]).fold(0.0, f32::max) - 0.5;
        assert!((width(&bigger[face]) - 0.55).abs() < 1e-5);
        assert_eq!(e.orbit.camera(), view);
        assert!(e.document.undo() && e.document.undo() && !e.document.undo());
    }

    #[test]
    fn every_uv_button_keeps_valid_coordinates() {
        let mut e = editing('3');
        press(&mut e, Key::Char('A'));
        tap(&mut e, "Crear coordenadas UV", 0);
        let mut last = state(&e).mesh.uvs.clone();
        for name in ["Caja", "Trozos", "Cilindro", "Esfera", "Desde la vista", "Girar 90°", "Encajar"] {
            tap(&mut e, name, 0);
            let uvs = state(&e).mesh.uvs.clone();
            assert!(uvs.iter().flatten().all(|c| c.is_finite()));
            assert!(uvs != last || ["Caja", "Desde la vista", "Encajar"].contains(&name), "{name}");
            last = uvs;
        }
        let all = last.iter().flatten();
        let (lo, hi) = all.fold((f32::MAX, f32::MIN), |(lo, hi), &c| (lo.min(c), hi.max(c)));
        assert!(lo.abs() < 1e-5 && (hi - 1.0).abs() < 1e-5, "{lo} {hi}");
    }

    #[test]
    fn extruded_walls_get_their_part_of_the_image() {
        let mut e = editing('3');
        let c = center(&e);
        click(&mut e, c);
        tap(&mut e, "Crear coordenadas UV", 0);
        press(&mut e, Key::Char('E'));
        write(&mut e, "1");
        press(&mut e, Key::Enter);
        let mesh = &state(&e).mesh;
        assert_eq!((mesh.faces.len(), mesh.uvs.len()), (10, 40));
        for uvs in (0..10).map(|f| mesh.face_uvs(f)) {
            let next = uvs.iter().cycle().skip(1);
            let area: f32 = uvs.iter().zip(next).map(|(a, b)| a[0] * b[1] - a[1] * b[0]).sum();
            assert!((area.abs() * 0.5 - 1.0).abs() < 1e-3, "{uvs:?}");
        }
        assert!(e.document.undo() && e.document.undo() && !e.document.undo());
    }

    #[test]
    fn the_material_page_places_by_uv_without_a_jump() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        e.document.scene.get_mut(ObjectId(0)).unwrap().material.pattern_scale = 3.0;
        tap(&mut e, "Material", 0);
        tap(&mut e, "Cuadros", 0);
        tap(&mut e, "Por UV", 0);
        let o = &e.document.scene.objects[0];
        assert!(o.material.mapped && o.material.pattern_scale == 1.0);
        let top = o.mesh.uvs().unwrap().iter().flatten().flatten().fold(0.0f32, |m, &c| m.max(c));
        assert_eq!(top, 2.0); // tres repeticiones centradas en 0,5
        tap(&mut e, "Trozos", 0);
        let uvs = e.document.scene.objects[0].mesh.uvs().unwrap();
        assert!(uvs.iter().flatten().flatten().all(|c| (0.0..=1.0).contains(c)));
    }

    #[test]
    fn importing_adds_every_object_as_one_step() {
        let folder = std::env::temp_dir().join(format!("edilpir-importar-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let path = folder.join("tres.glb");
        edilpir_exchange::export(&three().document.scene, &path).unwrap();
        let mut e = editor();
        e.event(Event::FileDropped(path.clone()));
        assert_eq!((e.document.scene.objects.len(), e.document.selected().len()), (4, 3), "{}", e.message);
        let names: HashSet<&str> = e.document.scene.objects.iter().map(|o| o.name.as_str()).collect();
        assert_eq!(names.len(), 4);
        assert!(e.document.undo() && !e.document.undo());
        std::fs::write(&path, b"glTF").unwrap();
        e.event(Event::FileDropped(path));
        assert!(!e.message.is_empty() && !e.document.undo());
        std::fs::remove_dir_all(&folder).unwrap();
    }

    // ---- animación

    /// Dos cubos: el segundo, a la derecha.
    fn pair() -> Editor {
        let mut e = editor();
        let copy = e.document.scene.duplicate(ObjectId(0)).unwrap();
        e.document.scene.get_mut(copy).unwrap().transform.position.x = 3.0;
        e.document.mark_saved();
        frame(&mut e);
        e
    }

    fn at(e: &Editor, id: u32) -> Vec3 {
        e.document.scene.get(ObjectId(id)).unwrap().transform.position
    }

    #[test]
    fn children_follow_and_can_be_dragged_in_the_list() {
        let mut e = pair();
        // Se arrastra la segunda fila hasta la primera.
        let (parent, child) = (find(&mut e, "objeto 0", 0), find(&mut e, "objeto 1", 0));
        drag_from(&mut e, child, parent);
        let of = |e: &Editor, id: u32| e.document.scene.get(ObjectId(id)).unwrap().parent();
        assert_eq!((of(&e, 1), of(&e, 0)), (Some(ObjectId(0)), None));
        // Al revés no se puede: se morderían la cola.
        let (parent, child) = (find(&mut e, "objeto 0", 0), find(&mut e, "objeto 1", 0));
        drag_from(&mut e, parent, child);
        assert_eq!(of(&e, 0), None);

        // Mover al padre mueve al hijo; elegir a los dos no lo mueve dos veces.
        for both in [false, true] {
            e.document.select_all(if both { vec![ObjectId(1), ObjectId(0)] } else { vec![ObjectId(0)] });
            press(&mut e, Key::Char('G'));
            write(&mut e, "X2");
            press(&mut e, Key::Enter);
            frame(&mut e);
            assert_eq!((at(&e, 0).x, at(&e, 1).x), (2.0, 5.0));
            assert!(e.document.undo());
            frame(&mut e);
            assert_eq!((at(&e, 0).x, at(&e, 1).x), (0.0, 3.0));
        }
        // Cancelar lo deja todo como estaba.
        let before = e.document.scene.clone();
        press(&mut e, Key::Char('G'));
        write(&mut e, "X2");
        frame(&mut e);
        press(&mut e, Key::Escape);
        frame(&mut e);
        assert!(e.document.scene == before);

        // La copia del padre lleva la copia del hijo.
        e.document.select(Some(ObjectId(0)));
        e.duplicate();
        press(&mut e, Key::Escape);
        frame(&mut e);
        press(&mut e, Key::Char('A'));
        press(&mut e, Key::Char('A'));
        let copies: Vec<_> = e.document.scene.objects.iter().map(|o| (o.id.0, o.parent())).collect();
        assert!(copies.len() == 2 || copies[3].1 == Some(ObjectId(copies[2].0)), "{copies:?}");

        // Plegar esconde al hijo; borrar al padre se lo lleva.
        tap(&mut e, "rama 0", 0);
        edilpir_ui::watch();
        frame(&mut e);
        assert!(edilpir_ui::spot("objeto 1", 0).is_none());
        e.document.select(Some(ObjectId(0)));
        press(&mut e, Key::Char('X'));
        assert!(e.document.scene.get(ObjectId(1)).is_none());
        assert!(e.document.undo() && at(&e, 1).x == 3.0);
        // Suelto se queda en su sitio y ya no lo sigue.
        e.document.select(Some(ObjectId(1)));
        e.release();
        e.document.scene.get_mut(ObjectId(0)).unwrap().transform.position.x = 9.0;
        frame(&mut e);
        assert_eq!((of(&e, 1), at(&e, 1).x), (None, 3.0));
    }

    #[test]
    fn groups_animate_what_they_hold() {
        let mut e = pair();
        press(&mut e, Key::Char('A'));
        e.event(Event::Key(Key::Char('G'), Modifiers { ctrl: true, shift: false }));
        frame(&mut e);
        let group = e.document.selection().unwrap();
        assert_eq!(at(&e, group.0).x, 1.5);
        press(&mut e, Key::Char('I'));
        e.go_to(20);
        press(&mut e, Key::Char('G'));
        write(&mut e, "Y4");
        press(&mut e, Key::Enter);
        frame(&mut e);
        // El hijo tiene además su propio movimiento.
        e.document.select(Some(ObjectId(1)));
        press(&mut e, Key::Char('I'));
        e.go_to(0);
        assert_eq!(at(&e, 1), vec3(3.0, 0.0, 0.0));
        press(&mut e, Key::Char('G'));
        write(&mut e, "X1");
        press(&mut e, Key::Enter);
        frame(&mut e);
        e.document.mark_saved();
        e.go_to(20);
        frame(&mut e);
        assert!((at(&e, 1) - vec3(3.0, 4.0, 0.0)).length() < 1e-4, "{:?}", at(&e, 1));
        e.go_to(0);
        frame(&mut e);
        assert!((at(&e, 1) - vec3(4.0, 0.0, 0.0)).length() < 1e-4);
        assert!(!e.document.has_unsaved_changes(), "pasar los fotogramas no es un cambio");
    }

    #[test]
    fn the_library_puts_materials_and_shapes_where_they_are_dropped() {
        let mut e = pair();
        e.event(Event::Key(Key::Char('M'), Modifiers { ctrl: false, shift: true }));
        frame(&mut e);
        e.document.select(Some(ObjectId(1)));
        tap(&mut e, "Metales", 0);
        frame(&mut e);
        // Un clic, a lo elegido; arrastrando, a lo que haya debajo.
        tap(&mut e, "Oro", 0);
        let metal = |e: &Editor, id: u32| e.document.scene.get(ObjectId(id)).unwrap().material.metallic;
        assert_eq!((metal(&e, 0), metal(&e, 1)), (0.0, 1.0));
        let (w, h) = (e.area.w as f32, e.area.h as f32);
        let (x, y) = project(&e.orbit.camera(), Vec3::ZERO, w, h).unwrap();
        let cube = (e.area.x + x as i32, e.area.y + y as i32);
        let copper = find(&mut e, "Cobre", 0);
        drag_from(&mut e, copper, cube);
        assert_eq!(metal(&e, 0), 1.0);
        assert!(e.document.undo() && metal(&e, 0) == 0.0);

        tap(&mut e, "Formas", 0);
        frame(&mut e);
        let shape = find(&mut e, "Esfera", 0);
        drag_from(&mut e, shape, cube);
        assert_eq!(e.document.scene.objects.len(), 3);
        // Descansa sobre lo que había, no dentro.
        assert!(e.document.scene.objects[2].transform.position.y > 0.3);
        assert!(e.document.undo() && !e.document.scene.objects.is_empty());
    }

    #[test]
    fn preferences_are_written_and_read() {
        let mut e = editor();
        press(&mut e, Key::Char('Z'));
        assert!(e.style == Style::Material);
        e.taste.size = 130;
        e.taste.grid = false;
        e.side.width = 21.5;
        let text = e.write_taste();
        let mut other = editor();
        other.read_taste(&text);
        assert!(other.taste == e.taste && other.style == e.style && other.side.width == 21.5);
        // Lo absurdo se ignora o se ajusta.
        other.read_taste("tema = 99\ncolor = -1\ntamaño = 100000\npanel = 4294967295\nnada\n= 3\nvista = 77\nrincones =");
        assert_eq!((other.taste.theme, other.taste.tint, other.taste.size), (3, e.taste.tint, 150));
        assert!(other.side.width <= 40.0);
        frame(&mut other);
    }

    #[test]
    fn the_magnet_moves_in_exact_steps() {
        let mut e = editor();
        e.document.select(Some(ObjectId(0)));
        let c = center(&e);
        move_to(&mut e, c);
        e.event(Event::Key(Key::Tab, Modifiers { ctrl: false, shift: true }));
        assert!(e.magnet && e.edit.is_none());
        press(&mut e, Key::Char('G'));
        press(&mut e, Key::Char('X'));
        move_to(&mut e, (c.0 + 133, c.1));
        frame(&mut e);
        let x = position(&e).x;
        assert!(x != 0.0 && x * 4.0 == (x * 4.0).round(), "{x}");
        // Lo escrito vale tal cual, y con Ctrl se apaga mientras se pulsa.
        e.event(Event::MouseMove { x: c.0 + 133, y: c.1, modifiers: Modifiers { ctrl: true, shift: false } });
        frame(&mut e);
        assert_ne!(position(&e).x * 4.0, (position(&e).x * 4.0).round());
        write(&mut e, "0.1");
        press(&mut e, Key::Enter);
        assert_eq!(position(&e).x, 0.1);
    }

    #[test]
    fn the_list_filters_by_name() {
        let mut e = pair();
        let id = e.document.scene.objects[1].id;
        e.document.scene.get_mut(id).unwrap().name = "Árbol".into();
        tap(&mut e, "Buscar un objeto", 0);
        "arb".chars().for_each(|c| {
            e.event(Event::Text(c));
        });
        edilpir_ui::watch();
        frame(&mut e);
        assert!(edilpir_ui::spot("objeto 1", 0).is_some() && edilpir_ui::spot("objeto 0", 0).is_none());
        press(&mut e, Key::Escape);
        edilpir_ui::watch();
        frame(&mut e);
        assert!(edilpir_ui::spot("objeto 0", 0).is_some());
        assert_eq!(e.document.scene.objects.len(), 2, "las letras no son atajos mientras se busca");
    }

    fn click_at(e: &mut Editor, x: i32, y: i32) {
        click(e, (x, y));
    }

    fn values(e: &Editor, name: &str) -> Vec<u32> {
        let object = e.document.scene.objects.iter().find(|o| *o.name == *name).unwrap();
        object.motion.frames().collect()
    }

    #[test]
    fn moving_an_animated_object_changes_its_key() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        press(&mut e, Key::Char('I'));
        e.go_to(20);
        press(&mut e, Key::Char('G'));
        write(&mut e, "X4");
        press(&mut e, Key::Enter);
        assert_eq!(values(&e, "Cubo"), [0, 20]);
        e.go_to(10);
        assert!((position(&e).x - 2.0).abs() < 1e-5);
        // Cambiar de fotograma no cuenta como cambio; deshacer vale en cualquiera.
        e.document.mark_saved();
        e.go_to(20);
        assert!(!e.document.has_unsaved_changes() && position(&e).x == 4.0);
        press(&mut e, Key::Char('G'));
        write(&mut e, "Y1");
        press(&mut e, Key::Escape);
        assert_eq!(position(&e), vec3(4.0, 0.0, 0.0));
        assert!(e.document.undo());
        assert_eq!((position(&e), values(&e, "Cubo")), (Vec3::ZERO, vec![0]));
        // Un campo del panel también pone la clave.
        tap(&mut e, "X", 0);
        write(&mut e, "3");
        press(&mut e, Key::Enter);
        frame(&mut e);
        assert_eq!((position(&e).x, values(&e, "Cubo")), (3.0, vec![0, 20]));
        e.go_to(0);
        assert_eq!(position(&e).x, 0.0);
    }

    #[test]
    fn the_timeline_scrubs_and_moves_keys() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        press(&mut e, Key::Char('I')); // abre la línea de tiempo
        frame(&mut e);
        let height = timeline::height(&e.font, 4, false, false, &e.document.scene.timeline);
        let bottom = 800 - 26;
        assert_eq!(e.area.y + e.area.h, bottom - height - 4);
        // La regla empieza cuatro letras a la derecha de la barra de la izquierda.
        let (left, wide) = (e.area.x + 17 * 4, e.area.w - 17 * 4 - 12);
        let at = |f: i32| left + (f as f32 / 100.0 * wide as f32).round() as i32;
        let ruler = bottom - height + 4 + (17 + 8 + 4) * 2 + 8;
        click_at(&mut e, at(40), ruler);
        assert_eq!(e.now(), 40);
        drag_from(&mut e, (at(40), ruler), (at(70), ruler));
        assert_eq!(e.now(), 70);
        assert_eq!(values(&e, "Cubo"), [0], "la regla no cambia claves");
        // La fila de claves de los objetos está bajo la regla.
        let keys = ruler - 8 + 17 + 4 + 4 + 6;
        drag_from(&mut e, (at(0), keys), (at(30), keys));
        assert_eq!((values(&e, "Cubo"), e.now()), (vec![30], 70));
        assert!(e.document.undo());
        assert_eq!(values(&e, "Cubo"), [0]);
        assert!(e.document.undo() && !e.document.undo());
    }

    #[test]
    fn curves_edit_keys_and_slopes() {
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        press(&mut e, Key::Char('I'));
        e.go_to(50);
        press(&mut e, Key::Char('G'));
        write(&mut e, "X4");
        press(&mut e, Key::Enter);
        e.go_to(100);
        press(&mut e, Key::Char('I'));
        e.go_to(0);
        e.strip.panel.graph.open = true;
        frame(&mut e);
        frame(&mut e);
        let bottom = 800 - 26;
        assert_eq!(e.area.y + e.area.h, bottom - timeline::height(&e.font, 4, true, false, &e.document.scene.timeline) - 4);
        // X va de 0 a 4, con un margen del 15 %.
        let (left, wide) = (e.area.x + 17 * 4, e.area.w - 17 * 4 - 12);
        let (top, tall) = (bottom - timeline::height(&e.font, 4, true, false, &e.document.scene.timeline) + timeline::height(&e.font, 4, false, false, &e.document.scene.timeline) + 25 + 4, 170);
        let at = |f: f32, v: f32| {
            let y = top as f32 + (4.6 - v) / 5.2 * tall as f32;
            (left + (f / 100.0 * wide as f32).round() as i32, y.round() as i32)
        };
        let x = |e: &Editor, f: f32| e.document.scene.objects[0].motion.at(f).unwrap()[0];
        assert_eq!(x(&e, 75.0), 4.0);
        // Un clic elige la clave sin cambiar nada; arrastrarla cambia ambas cosas.
        e.document.mark_saved();
        click_at(&mut e, at(50.0, 4.0).0, at(50.0, 4.0).1);
        assert!(!e.document.has_unsaved_changes() && e.now() == 0);
        drag_from(&mut e, at(50.0, 4.0), at(40.0, 3.0));
        assert_eq!(values(&e, "Cubo"), [0, 40, 100]);
        assert!((x(&e, 40.0) - 3.0).abs() < 0.05, "{}", x(&e, 40.0));
        assert!(e.document.undo());
        frame(&mut e);
        // La pendiente de salida está a un tercio del tramo. Al bajarla, la curva
        // deja de ser plana a los dos lados.
        click_at(&mut e, at(50.0, 4.0).0, at(50.0, 4.0).1);
        let handle = at(50.0 + 50.0 / 3.0, 4.0);
        drag_from(&mut e, handle, (handle.0, at(0.0, 2.0).1));
        assert!(x(&e, 55.0) < 3.8 && x(&e, 45.0) > 4.1, "{} {}", x(&e, 55.0), x(&e, 45.0));
        assert_eq!(x(&e, 50.0), 4.0);
        // El botón la devuelve a como estaba.
        tap(&mut e, "Pendiente automática", 0);
        assert_eq!(x(&e, 75.0), 4.0);
        assert!(e.document.undo() && x(&e, 55.0) < 3.8);
        assert!(e.document.undo() && x(&e, 55.0) == 4.0);
        // La rueda acerca el tiempo alrededor del ratón.
        move_to(&mut e, at(50.0, 0.0));
        e.event(Event::Wheel(4.0, Modifiers::default()));
        frame(&mut e);
        click_at(&mut e, at(100.0, 0.0).0, top - 60);
        assert!((68..=72).contains(&e.now()), "{}", e.now());
        e.event(Event::Wheel(-9.0, Modifiers::default()));
        frame(&mut e);
        click_at(&mut e, at(90.0, 0.0).0, top - 60);
        assert_eq!(e.now(), 90);
    }

    #[test]
    fn the_camera_is_animated_and_playback_runs() {
        let mut e = editor();
        press(&mut e, Key::Space);
        assert!(!e.advance_playback(), "sin claves no hay nada que reproducir");
        let first = e.orbit.values();
        press(&mut e, Key::Char('I'));
        e.go_to(10);
        e.orbit.rotate(-900.0, 0.0);
        e.orbit.zoom(3.0);
        let second = e.orbit.values();
        press(&mut e, Key::Char('I'));
        e.go_to(0);
        assert_eq!(e.orbit.values(), first);
        e.go_to(99);
        // Es la misma vista, por el camino corto.
        assert!((e.orbit.values()[4] - first[4]).abs() < 3.2);
        assert!((e.orbit.values()[4].sin() - second[4].sin()).abs() < 1e-5);
        e.document.scene.timeline.end = 3;
        e.go_to(0);
        press(&mut e, Key::Space);
        let mut seen = HashSet::new();
        let start = Instant::now();
        while seen.len() < 4 && start.elapsed() < Duration::from_secs(20) {
            assert!(e.draw(200, 200, 1.0).1);
            seen.insert(e.now());
        }
        assert_eq!(seen, HashSet::from([0, 1, 2, 3]));
        press(&mut e, Key::Space);
        assert!(!e.advance_playback());
    }

    #[test]
    fn sequences_are_written_to_a_new_folder() {
        let folder = std::env::temp_dir().join(format!("edilpir-secuencia-{}", std::process::id()));
        std::fs::create_dir_all(folder.join("vuelta")).unwrap();
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        press(&mut e, Key::Char('I'));
        e.go_to(2);
        press(&mut e, Key::Char('G'));
        write(&mut e, "X2");
        press(&mut e, Key::Enter);
        e.document.scene.timeline.end = 2;
        e.go_to(0);
        e.strip.panel.samples = 1;
        e.export_sequence(&folder.join("vuelta.png"));
        while e.sequence.is_some() {
            frame(&mut e);
        }
        let files: Vec<Vec<u8>> = (0..3)
            .map(|i| std::fs::read(folder.join(format!("vuelta 2/vuelta_{i:04}.png"))).unwrap())
            .collect();
        assert_eq!(Texture::new("0", files[0].clone()).unwrap().size(), (1280, 720));
        assert!(files[0] != files[1] && files[1] != files[2]);
        assert_eq!((e.now(), std::fs::read_dir(folder.join("vuelta")).unwrap().count()), (0, 0));

        e.export_sequence(&folder.join("vuelta.png"));
        press(&mut e, Key::Escape);
        assert!(e.sequence.is_none() && e.message.starts_with("Cancelado"));
        e.strip.panel.size = 2;
        for (name, start) in [("vuelta.gif", &b"GIF8"[..]), ("vuelta.avi", b"RIFF"), ("vuelta.mp4", b"\0\0\0\x20ftyp")] {
            e.export_sequence(&folder.join(name));
            while e.sequence.is_some() {
                frame(&mut e);
            }
            assert!(std::fs::read(folder.join(name)).unwrap().starts_with(start));
        }
        std::fs::remove_dir_all(&folder).unwrap();
    }

    #[test]
    fn clips_are_added_moved_written_and_exported() {
        let folder = std::env::temp_dir().join(format!("edilpir-montaje-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let photo = folder.join("Foto.png");
        let mut image = Image::new(16, 9);
        image.pixels_mut().fill(0xFF0000);
        crate::save_png(&photo, &image).unwrap();
        let mut e = editor();
        press(&mut e, Key::Escape);
        // Con la animación cerrada, una imagen que se suelta es una textura.
        e.event(Event::FileDropped(photo.clone()));
        assert!(!e.document.scene.timeline.has_clips());
        e.strip.open = true;
        e.go_to(10);
        frame(&mut e);
        let seen = |e: &mut Editor, (x, y): (i32, i32)| {
            frame(e);
            e.frame[y as usize * SIZE.0 + x as usize]
        };
        let corner = |e: &mut Editor| {
            frame(e);
            (e.area.x + e.area.w / 2 - 30, e.area.y + e.area.h - 40)
        };
        let place = corner(&mut e);
        let before = seen(&mut e, place);
        e.event(Event::FileDropped(photo));
        let clip = |e: &Editor, i: usize| e.document.scene.timeline.clips[i].clone();
        assert!(clip(&e, 0).name() == "Foto" && clip(&e, 0).start == 10, "{}", e.message);
        let place = corner(&mut e);
        assert!(before != 0xFF0000 && seen(&mut e, place) == 0xFF0000);
        // Antes de que empiece no se ve, y con la animación cerrada tampoco.
        e.go_to(9);
        assert!(seen(&mut e, place) != 0xFF0000);
        e.go_to(12);
        e.strip.open = false;
        assert!(seen(&mut e, place) != 0xFF0000);
        e.strip.open = true;
        frame(&mut e);
        // La fila del montaje es la última: se mueve y se recorta como los sonidos.
        let (left, wide) = (e.area.x + 17 * 4, e.area.w - 17 * 4 - 12);
        let last = e.document.scene.timeline.end as f32;
        let at = |f: f32| left + (f / last * wide as f32) as i32;
        let (y, end) = (800 - 24 - 17, 10 + clip(&e, 0).length);
        drag_from(&mut e, (at(15.0), y), (at(25.0), y));
        assert!(clip(&e, 0).start.abs_diff(20) <= 1, "{}", clip(&e, 0).start);
        e.step_history(true);
        assert_eq!(clip(&e, 0).start, 10);
        drag_from(&mut e, (left + wide - 2, y), (at(last - 20.0) - 2, y));
        assert!((clip(&e, 0).start + clip(&e, 0).length).abs_diff(end - 20) <= 1);
        e.go_to(20);
        tap(&mut e, "Partir aquí", 0);
        assert!(clip(&e, 1).start == 20 && clip(&e, 0).length == 10, "{}", e.message);
        tap(&mut e, "Quitar", 0);
        assert!(clip(&e, 1).is_empty() && !clip(&e, 0).is_empty());

        // Un título se escribe al ponerlo, y se puede cambiar.
        e.add_plain_clip(true);
        frame(&mut e);
        "Año 3".chars().for_each(|c| drop(e.event(Event::Text(c))));
        press(&mut e, Key::Enter);
        assert_eq!(clip(&e, 1).name(), "Año 3");
        tap(&mut e, "Escribir", 0);
        "!".chars().for_each(|c| drop(e.event(Event::Text(c))));
        press(&mut e, Key::Escape);
        assert_eq!(clip(&e, 1).name(), "Año 3");

        // Exportado, lo que se vuelve a abrir es lo que se puso.
        e.document.scene.timeline.end = 5;
        e.document.scene.timeline.clips.fill(Default::default());
        e.document.scene.add_clip(edilpir_scene::Clip::card([0.0, 0.0, 1.0], 0, 6)).unwrap();
        (e.strip.panel.samples, e.strip.panel.size) = (1, 2);
        let film = folder.join("azul.avi");
        e.export_sequence(&film);
        while e.sequence.is_some() {
            frame(&mut e);
        }
        e.document.scene.timeline.clips.fill(Default::default());
        e.go_to(0);
        e.event(Event::FileDropped(film));
        assert!(clip(&e, 0).kind() == edilpir_scene::ClipKind::Film && clip(&e, 0).length == 6, "{}", e.message);
        let place = corner(&mut e);
        let blue = seen(&mut e, place);
        assert!(blue & 0xFF > 250 && blue >> 8 < 0x0404, "{blue:06x}");
        // Un vídeo como los de un móvil, con su sonido.
        e.document.scene.timeline.clips.fill(Default::default());
        let phone = folder.join("movil.mp4");
        std::fs::write(&phone, include_bytes!("../../kernels/native/woven.mp4")).unwrap();
        e.event(Event::FileDropped(phone));
        assert!(clip(&e, 0).kind() == edilpir_scene::ClipKind::Film && clip(&e, 0).length == 12, "{}", e.message);
        assert!(!e.document.scene.timeline.sounds[0].is_empty(), "{}", e.message);
        let red = seen(&mut e, place);
        assert!(red >> 16 > 200 && red & 0xFF < 60, "{red:06x}");
        std::fs::write(folder.join("Mal.avi"), b"RIFF").unwrap();
        e.add_clip(&folder.join("Mal.avi"));
        assert!(e.message.contains("Mal.avi"));
        std::fs::remove_dir_all(&folder).unwrap();
    }

    #[test]
    fn clips_are_animated_with_keys() {
        let mut e = editor();
        press(&mut e, Key::Escape);
        e.strip.open = true;
        let title = edilpir_scene::Clip::title("Hola", 10, 41);
        e.document.scene.add_clip(title).unwrap();
        e.strip.panel.clip = 1;
        let clip = |e: &Editor| e.document.scene.timeline.clips[0].clone();
        e.go_to(10);
        tap(&mut e, "Clave", 0);
        assert!(clip(&e).keys.has(10), "{}", e.message);
        // En otro fotograma, cambiar un valor pone otra clave.
        e.go_to(40);
        let at = find(&mut e, "X", 0);
        drag_from(&mut e, at, (at.0 + 60, at.1));
        let moved = clip(&e);
        let far = moved.look(40)[1];
        assert!(moved.keys.has(40) && far > 0.52 && moved.look(10)[1] == 0.5, "{far}");
        assert!((moved.look(25)[1] - (0.5 + far) / 2.0).abs() < 0.01);
        // El paso, y mover la clave por su rombo, y la pieza con ellas.
        tap(&mut e, "Suave", 0);
        assert_eq!(clip(&e).keys.ease_at(40).unwrap().1, edilpir_scene::Ease::Linear);
        let (left, wide) = (e.area.x + 17 * 4, e.area.w - 17 * 4 - 12);
        let x = |f: f32| left + (f / 100.0 * wide as f32).round() as i32;
        let base = 800 - 24 - 8;
        drag_from(&mut e, (x(40.0), base), (x(30.0), base));
        assert!(clip(&e).keys.has(30) && !clip(&e).keys.has(40), "{:?}", clip(&e).keys);
        drag_from(&mut e, (x(20.0), base - 9), (x(40.0), base - 9));
        assert_eq!((clip(&e).start, clip(&e).keys.frames().collect::<Vec<_>>()), (30, vec![30, 50]));
        assert_eq!(clip(&e).look(50)[1], far);
        // En las curvas se ven las suyas.
        tap(&mut e, "Curvas", 0);
        assert_eq!(e.curve().2, 5);
        tap(&mut e, "Posición", 0);
        tap(&mut e, "Curvas", 0);
        // Quitadas todas, se queda como estaba.
        for f in [30, 50] {
            e.go_to(f);
            tap(&mut e, "Clave", 0);
        }
        assert!(clip(&e).keys.is_empty() && clip(&e).at[0] == far);
        // Elegirla de un clic no empieza a escribir en ningún control.
        e.strip.panel.clip = 0;
        frame(&mut e);
        click(&mut e, (x(45.0), base - 9));
        assert!(e.strip.panel.clip == 1 && !e.input.is_typing(), "{}", e.strip.panel.clip);
        e.step_history(true);
        assert!(clip(&e).keys.has(50));
    }

    // ---- mapas

    #[test]
    fn maps_are_loaded_shown_and_removed() {
        let folder = std::env::temp_dir().join(format!("edilpir-mapas-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let path = folder.join("altura.png");
        let mut image = Image::new(8, 8);
        image.pixels_mut().iter_mut().enumerate().for_each(|(i, p)| *p = (i as u32 % 8) * 0x101010);
        crate::save_png(&path, &image).unwrap();
        let mut e = editor();
        let c = center(&e);
        click(&mut e, c);
        for slot in [Slot::Relief, Slot::Roughness, Slot::Metallic] {
            e.set_texture(&path, slot);
        }
        let o = &e.document.scene.objects[0];
        assert!(o.maps.all().iter().all(|m| m.is_some()) && o.texture.is_none());
        assert_eq!((o.material.metallic, o.material.roughness, o.material.pattern), (1.0, 1.0, Pattern::Plain));
        // La altura se convierte en normales: en azul, hacia fuera.
        let normal = o.maps.relief.as_ref().unwrap().levels[0].2[3].to_le_bytes();
        assert!(normal[2] > 100 && normal[0] != normal[2], "{normal:?}");
        tap(&mut e, "Material", 0);
        let name = e.document.scene.objects[0].maps.relief.as_ref().unwrap().name.clone();
        assert_eq!(tap(&mut e, &name, 0), Some(Request::OpenTexture(Slot::Relief)));
        tap(&mut e, "Quitar", 0);
        assert!(e.document.scene.objects[0].maps.relief.is_none());
        assert!(e.document.undo() && e.document.scene.objects[0].maps.relief.is_some());
        std::fs::remove_dir_all(&folder).unwrap();
    }

    // ---- escultura

    /// Esfera en modo escultura.
    /// Espera a que esté la simulación y pasa a un fotograma.
    fn simulated(e: &mut Editor, at: u32) -> Scene {
        while !e.is_simulated(u32::MAX) {
            std::thread::yield_now();
        }
        e.go_to(at);
        frame(e);
        e.display()
    }

    #[test]
    fn physics_moves_what_is_seen_and_not_the_document() {
        use edilpir_scene::{Physics, PhysicsKind};
        let mut e = editor();
        e.document.scene.timeline.end = 30;
        e.document.scene.add("Suelo", Arc::new(plane(20.0)), false).physics = Physics::new(PhysicsKind::Wall);
        e.document.scene.get_mut(ObjectId(0)).unwrap().transform.position.y = 2.0;
        e.document.select(Some(ObjectId(0)));
        frame(&mut e);
        tap(&mut e, "Física", 0);
        assert_eq!(e.side.tab, Tab::Physics);
        tap(&mut e, "Rígido", 0);
        assert_eq!(e.document.scene.objects[0].physics.kind, PhysicsKind::Solid);
        assert_eq!(e.document.steps(), 1);

        press(&mut e, Key::Space);
        let since = Instant::now();
        while e.now() < 3 && since.elapsed().as_secs() < 20 {
            frame(&mut e);
        }
        press(&mut e, Key::Space);
        let y = |s: &Scene| s.objects[0].transform.position.y;
        let shown = simulated(&mut e, 30);
        assert!((y(&shown) - 0.51).abs() < 0.01 && position(&e).y == 2.0 && e.document.steps() == 1, "{}", y(&shown));
        // La vista se reutiliza mientras no cambia nada, y se elige donde se ve.
        assert!(e.display() == shown);
        let at = on_screen(&e, vec3(0.0, 0.5, 0.0));
        e.document.select(None);
        click(&mut e, at);
        assert_eq!(e.document.selection(), Some(ObjectId(0)));

        // Mover vuelve al principio.
        press(&mut e, Key::Char('G'));
        assert_eq!(e.now(), 0);
        press(&mut e, Key::Escape);
        simulated(&mut e, 30);
        tap(&mut e, "Convertir en claves", 0);
        assert_eq!(e.document.scene.objects[0].physics.kind, PhysicsKind::Wall, "{}", e.message);
        assert!((position(&e).y - 0.51).abs() < 0.01 && !e.document.scene.is_physical());
        e.go_to(0);
        assert!((position(&e).y - 2.0).abs() < 1e-4);
        assert!(e.document.undo() && e.document.scene.is_physical());
    }

    #[test]
    fn a_cloth_is_pinned_and_becomes_a_mesh() {
        use edilpir_scene::{Physics, PhysicsKind};
        let mut scene = Scene::default();
        scene.timeline.end = 20;
        let sheet = plane(2.0).modified(&edilpir_geometry::Modifiers { smooth: 4, ..Default::default() }).unwrap();
        let cloth = scene.add("Trapo", Arc::new(sheet), true);
        cloth.physics = Physics::new(PhysicsKind::Cloth);
        let mut e = Editor::new(scene);
        e.document.select(Some(ObjectId(0)));
        e.side.tab = Tab::Physics;
        frame(&mut e);
        tap(&mut e, "Por arriba", 0); // tendida, un lado
        let pins = e.document.scene.objects[0].pinned().len();
        assert_eq!(pins, 7); // las esquinas se han redondeado
        let shown = simulated(&mut e, 20);
        let low = |s: &Scene| Scene::bounds(&s.objects).unwrap().0.y;
        assert!(low(&shown) < -0.5 && low(&e.document.scene) > -0.01);
        tap(&mut e, "Dejar la malla como se ve", 0);
        assert!((low(&e.document.scene) - low(&shown)).abs() < 1e-4, "{}", e.message);
        assert_eq!(e.document.scene.objects[0].physics.kind, PhysicsKind::None);
        assert!(e.document.undo() && low(&e.document.scene) > -0.01);
        // En modo edición se sujeta por lo que esté elegido.
        e.go_to(0);
        press(&mut e, Key::Tab);
        e.side.tab = Tab::Physics;
        press(&mut e, Key::Char('A'));
        frame(&mut e);
        tap(&mut e, "Selección", 0);
        let o = &e.document.scene.objects[0];
        assert_eq!(o.pinned().len(), o.base().positions().len());
        tap(&mut e, "Soltar", 0);
        assert!(e.document.scene.objects[0].pins().is_empty());
    }

    /// Una malla en modo escultura.
    fn sculpting(mesh: Mesh) -> Editor {
        let mut scene = Scene::default();
        scene.add("Malla", Arc::new(mesh), true);
        let mut e = Editor::new(scene);
        frame(&mut e);
        let c = center(&e);
        click(&mut e, c);
        press(&mut e, Key::Char('E'));
        assert!(e.sculpt.is_some());
        e.brush = Default::default();
        e
    }

    fn reach(e: &Editor) -> (f32, f32) {
        let lengths = mesh(e).positions().iter().map(|p| p.length());
        lengths.fold((f32::MAX, 0.0), |(lo, hi), l| (lo.min(l), hi.max(l)))
    }

    #[test]
    fn brushes_shape_the_mesh_in_one_undo_step() {
        let ctrl = Modifiers { ctrl: true, ..Default::default() };
        let mut e = sculpting(sphere(1.0, 64, 32));
        let (original, view, c) = (mesh(&e).clone(), e.orbit.camera(), center(&e));
        drag_with(&mut e, c, (c.0 + 60, c.1), Modifiers::default());
        assert!(reach(&e).1 > 1.02 && reach(&e).0 > 0.99, "{:?}", reach(&e));
        assert_eq!(e.orbit.camera(), view, "esculpir no gira la vista");
        assert_eq!(mesh(&e).triangles(), original.triangles());
        // Simétrico respecto a X, salvo por las diagonales de los triángulos.
        let near = |p: Vec3| mesh(&e).positions().iter().any(|q| (*q - p).length() < 0.01);
        assert!(mesh(&e).positions().iter().all(|p| near(vec3(-p.x, p.y, p.z))));
        // Suavizar lo rebaja.
        let high = reach(&e).1;
        press(&mut e, Key::Char('2'));
        (0..6).for_each(|_| drag_with(&mut e, c, (c.0 + 60, c.1), Modifiers::default()));
        assert!(reach(&e).1 < high);
        (0..7).for_each(|_| assert!(e.document.undo()));
        assert!(!e.document.undo() && Arc::ptr_eq(mesh(&e), &original));
        frame(&mut e);

        press(&mut e, Key::Char('1'));
        drag_with(&mut e, c, (c.0 + 60, c.1), ctrl);
        assert!(reach(&e).0 < 0.98 && reach(&e).1 < 1.001);
        assert!(e.document.undo());
        frame(&mut e);
        assert!(e.sculpt.is_some());

        // Fuera de la malla, el arrastre gira; el pincel no toca nada.
        let corner = everything(&e)[0];
        drag_with(&mut e, corner, (corner.0 + 50, corner.1), ctrl);
        assert!(e.orbit.camera() != view && !e.document.undo());
    }

    #[test]
    fn grab_follows_the_cursor_and_escape_cancels() {
        let mut e = sculpting(sphere(1.0, 64, 32));
        let (original, c) = (mesh(&e).clone(), center(&e));
        press(&mut e, Key::Char('3'));
        let to = (c.0 + 90, c.1 - 40);
        drag_with(&mut e, c, to, Modifiers::default());
        // El punto del que se tiró queda bajo el cursor.
        let near = |e: &Editor, at: (i32, i32)| {
            let points = mesh(e).positions().iter().zip(original.positions()).filter(|(p, q)| p != q);
            let distance = |p: Vec3| {
                let (x, y) = on_screen(e, p);
                ((x - at.0) as f32).hypot((y - at.1) as f32)
            };
            points.map(|(p, _)| distance(*p)).fold(f32::MAX, f32::min)
        };
        assert!(near(&e, to) < 12.0, "{}", near(&e, to));
        assert!(e.document.undo());
        frame(&mut e);

        let (x, y) = c;
        e.event(Event::MouseDown { button: Button::Left, x, y, modifiers: Modifiers::default() });
        move_to(&mut e, to);
        frame(&mut e);
        assert!(!Arc::ptr_eq(mesh(&e), &original));
        press(&mut e, Key::Escape);
        assert!(Arc::ptr_eq(mesh(&e), &original) && !e.document.undo() && e.sculpt.is_some());
        e.event(Event::MouseUp { button: Button::Left, x: to.0, y: to.1 });
        // Tab sale; el modo termina también con su objeto.
        press(&mut e, Key::Tab);
        assert!(e.sculpt.is_none() && e.edit.is_none());
        press(&mut e, Key::Char('E'));
        e.document.select(None);
        frame(&mut e);
        assert!(e.sculpt.is_none());
    }

    /// Sobre un cubo de 8 vértices, el pincel crea lo que necesita.
    #[test]
    fn dynamic_detail_grows_under_the_brush() {
        let mut e = sculpting(cube(2.0));
        let c = center(&e);
        let original = mesh(&e).clone();
        press(&mut e, Key::Char('D'));
        drag_with(&mut e, c, (c.0 + 60, c.1), Modifiers::default());
        let bump = mesh(&e).clone();
        assert!(bump.positions().len() > 100 && bump.polygons().is_none(), "{}", bump.positions().len());
        assert!(reach(&e).1 > 1.0);
        // Tirar saca un cuerno, con triángulos del mismo tamaño en toda su altura.
        press(&mut e, Key::Char('3'));
        drag_with(&mut e, c, (c.0, c.1 - 260), Modifiers::default());
        assert!(mesh(&e).positions().len() > bump.positions().len() + 100);
        let edit = edilpir_geometry::EditMesh::from(&**mesh(&e));
        let (v, f) = (edit.positions.len(), edit.faces.len());
        assert_eq!((edit.edges().len(), v + f), (f * 3 / 2, f * 3 / 2 + 2), "sigue cerrada");
        let count = mesh(&e).positions().len();
        // Unir lo pequeño con un detalle más basto la aligera.
        (e.brush.detail, e.brush.size, e.brush.simplify) = (50.0, 200.0, true);
        press(&mut e, Key::Char('2'));
        drag_with(&mut e, c, (c.0 + 60, c.1), Modifiers::default());
        assert!(mesh(&e).positions().len() < count * 2 / 3, "{} {count}", mesh(&e).positions().len());
        (0..3).for_each(|_| assert!(e.document.undo()));
        assert!(!e.document.undo() && Arc::ptr_eq(mesh(&e), &original));
        frame(&mut e);
        // Sin él, los polígonos se conservan.
        press(&mut e, Key::Char('D'));
        drag_with(&mut e, c, (c.0 + 60, c.1), Modifiers::default());
        assert!(mesh(&e).positions().len() == 8);
    }

    #[test]
    fn sculpting_keeps_uvs_and_modifiers() {
        let mut e = sculpting(sphere(1.0, 64, 32));
        let c = center(&e);
        let object = e.document.scene.get_mut(ObjectId(0)).unwrap();
        uv::map_object(object, None).unwrap();
        let modifiers = edilpir_geometry::Modifiers { count: 2, ..Default::default() };
        object.set_modifiers(modifiers).unwrap();
        frame(&mut e);
        let before = e.document.scene.objects[0].clone();
        drag_with(&mut e, c, (c.0 + 30, c.1), Modifiers::default());
        let after = &e.document.scene.objects[0];
        assert_eq!(after.base().uvs(), before.base().uvs());
        assert!(after.base().positions() != before.base().positions());
        assert_eq!(after.mesh.triangles().len(), before.mesh.triangles().len());
        assert_eq!(*after.modifiers(), modifiers);
    }

    // ---- modo esqueleto

    #[test]
    fn a_skeleton_is_drawn_posed_and_animated() {
        let mut scene = Scene::default();
        scene.add("Brazo", Arc::new(cylinder(0.3, 2.0, 24).subdivided().subdivided()), true);
        let mut e = Editor::new(scene);
        frame(&mut e);
        press(&mut e, Key::Char('H'));
        assert!(e.skeleton.is_none() && !e.message.is_empty());
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        press(&mut e, Key::Char('H'));
        frame(&mut e);
        let bones = |e: &Editor| e.document.scene.objects[0].bones().to_vec();
        // Tres puntos de abajo arriba: dos huesos, por el eje del cilindro.
        for y in [-0.5, 0.0, 0.5] {
            let at = on_screen(&e, vec3(0.0, y, 0.0));
            click(&mut e, at);
        }
        let made = bones(&e);
        assert_eq!((made.len(), made[1].parent()), (2, Some(0)));
        for (p, y) in [(made[0].head, -0.5), (made[0].tail, 0.0), (made[1].tail, 0.5)] {
            assert!((p - vec3(0.0, y, 0.0)).length() < 0.06, "{p:?}");
        }
        // Mover una articulación mueve los dos huesos que se unen en ella.
        let (middle, other) = (on_screen(&e, made[0].tail), on_screen(&e, vec3(0.0, 0.2, 0.0)));
        drag_from(&mut e, middle, other);
        assert!((bones(&e)[0].tail.y - 0.2).abs() < 0.05 && bones(&e)[1].head == bones(&e)[0].tail);
        assert!(e.document.undo() && bones(&e) == made);

        press(&mut e, Key::Char('2'));
        press(&mut e, Key::Char('I'));
        e.go_to(10);
        frame(&mut e);
        let tip = on_screen(&e, bones(&e)[1].tail);
        drag_from(&mut e, tip, (tip.0 + 120, tip.1 + 60));
        let object = &e.document.scene.objects[0];
        let reached = on_screen(&e, object.bone_matrices()[1].point(object.bones()[1].tail));
        assert!((reached.0 - tip.0 - 120).abs() < 6 && (reached.1 - tip.1 - 60).abs() < 6, "{tip:?} {reached:?}");
        assert!(object.has_key(0) && object.has_key(10) && object.mesh.positions() != object.base().positions());
        assert_eq!(e.posed_bone(), Some(1));
        // Una clave de más o un clic sin arrastrar no dejan rastro.
        let steps = |e: &mut Editor| std::iter::from_fn(|| e.document.undo().then_some(())).count();
        let (x, y) = reached;
        click(&mut e, (x, y));
        e.go_to(0);
        assert!(Arc::ptr_eq(mesh(&e), e.document.scene.objects[0].base()));
        e.go_to(10);
        // Al esculpir se ve en reposo, y al salir vuelve la postura.
        press(&mut e, Key::Escape);
        press(&mut e, Key::Tab);
        press(&mut e, Key::Char('E'));
        frame(&mut e);
        assert!(e.sculpt.is_some() && Arc::ptr_eq(mesh(&e), e.document.scene.objects[0].base()));
        press(&mut e, Key::Escape);
        frame(&mut e);
        assert!(!Arc::ptr_eq(mesh(&e), e.document.scene.objects[0].base()));
        assert_eq!(steps(&mut e), 4);
        assert!(bones(&e).is_empty());
    }

    #[test]
    fn weights_are_shown_and_painted() {
        let mut scene = Scene::default();
        scene.add("Brazo", Arc::new(cylinder(0.3, 2.0, 24).subdivided().subdivided()), true);
        let mut e = Editor::new(scene);
        let id = e.document.scene.objects[0].id;
        e.document.select(Some(id));
        press(&mut e, Key::Char('H'));
        press(&mut e, Key::Char('3'));
        assert!(!e.is_painting() && !e.message.is_empty());
        frame(&mut e);
        for y in [-0.7, 0.0, 0.7] {
            let at = on_screen(&e, vec3(0.0, y, 0.0));
            click(&mut e, at);
            if y == 0.0 {
                // También con un solo hueso.
                press(&mut e, Key::Char('3'));
                frame(&mut e);
                assert!(e.is_painting());
                press(&mut e, Key::Char('1'));
            }
        }
        let color = |e: &mut Editor, y: f32| {
            let (x, y) = on_screen(e, vec3(0.15, y, 0.3));
            let (pixels, ..) = e.draw(SIZE.0, SIZE.1, 1.0);
            let c = pixels[y as usize * SIZE.0 + x as usize];
            ((c >> 16 & 255) as i32, (c & 255) as i32)
        };
        press(&mut e, Key::Char('3'));
        frame(&mut e);
        // Un clic en una articulación elige otro hueso y no pinta.
        assert_eq!(e.painted_bone(), Some(1));
        let root = on_screen(&e, e.document.scene.objects[0].bones()[0].head);
        click(&mut e, root);
        assert_eq!(e.painted_bone(), Some(0));
        assert!(!e.document.scene.objects[0].is_painted());
        // Rojo abajo y azul arriba.
        let (low, high) = (color(&mut e, -0.45), color(&mut e, 0.6));
        assert!(low.0 > low.1 + 40 && high.1 > high.0 + 40, "{low:?} {high:?}");
        let part = |e: &Editor| {
            let mut o = e.document.scene.objects[0].clone();
            let o = Shared::make_mut(&mut o);
            let up: Vec<bool> = o.base().positions().iter().map(|p| p.y > 0.3).collect();
            let list = o.weights().unwrap().into_iter().zip(up).filter(|(_, up)| *up);
            list.flat_map(|(w, _)| w.bones.into_iter().zip(w.parts)).filter(|(b, _)| *b == 0).map(|(_, p)| p).sum::<f32>()
        };
        let before = part(&e);
        let cold = color(&mut e, 0.5);
        let (from, to) = (on_screen(&e, vec3(-0.05, 0.4, 0.25)), on_screen(&e, vec3(0.2, 0.5, 0.2)));
        drag_from(&mut e, from, to);
        assert!(e.document.scene.objects[0].is_painted() && part(&e) > before + 1.0, "{before} {}", part(&e));
        let warm = color(&mut e, 0.5);
        assert!(warm.1 > cold.1 + 20, "{warm:?} {cold:?}");
        // Una pincelada, un paso del historial; Esc la deshace a medias.
        let painted = part(&e);
        e.event(Event::MouseDown { button: Button::Left, x: from.0, y: from.1, modifiers: Modifiers::default() });
        move_to(&mut e, to);
        frame(&mut e);
        assert!(part(&e) > painted);
        press(&mut e, Key::Escape);
        assert_eq!(part(&e), painted);
        e.event(Event::MouseUp { button: Button::Left, x: to.0, y: to.1 });
        assert!(e.document.undo() && part(&e) == before);
        assert!(!e.document.scene.objects[0].is_painted() && e.document.redo());
        press(&mut e, Key::Tab);
        assert!(e.skeleton.is_none());
    }

    fn drag_from(e: &mut Editor, from: (i32, i32), to: (i32, i32)) {
        drag_with(e, from, to, Modifiers::default());
    }
}
