//! Los paneles que rodean a la vista.
//!
//! Son del núcleo (`crates/kernels/native/bars.zig` y `side.zig`): los dibuja y dice
//! qué se ha hecho en ellos. Aquí se le da lo que enseñan, y lo que se ha hecho se
//! aplica al documento.

use super::skeleton::{Joint, Task};
use super::settings::Taste;
use super::start::Page;
use super::{Axis, Editor, MAX_PASSES, Modal, Request, Slot, skeleton, uv};
use crate::orbit::native;
use edilpir_geometry::{
    Mesh, Modifiers, Solid, Unwrap, capsule, cone, cube, cylinder, gear, plane, sphere, spring, stairs, terrain, torus, tube,
};
use edilpir_kernels::sculpt::Brush;
use edilpir_kernels::view::{MotionKind, Tool};
use edilpir_math::Vec3;
use edilpir_raster::Style;
use edilpir_scene::{Breaking, Clones, Curve, Hair, Knot, Letters, Swarm, SwarmShape,
    Document, Material, Object, ObjectId, Pattern, Physics, PhysicsKind, Role, Scene, Shared, Transform, WeightMode, World,
};
use edilpir_platform::{Key, Pointer};
use edilpir_ui::{Rect, Ui, Words};
use std::f32::consts::{FRAC_PI_2, PI};
use std::ffi::c_void;
use std::ptr::null;

/// Que no hay ninguno.
pub(super) const NONE: u32 = u32::MAX;

/// Lo que se ha pedido con un botón. El orden es el del núcleo.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(u32)]
#[allow(dead_code)] // casi todos los crea el núcleo
pub(super) enum Order {
    #[default]
    None,
    New,
    Open,
    Save,
    SaveAs,
    ExportModel,
    ExportImage,
    Undo,
    Redo,
    Live,
    Denoise,
    Timeline,
    Box,
    Key,
    Tool,
    Shape,
    Mode,
    Duplicate,
    Subdivide,
    Delete,
    Task,
    KeyPose,
    Rest,
    NewChain,
    DeleteBone,
    Dynamic,
    Bone,
    ForgetWeights,
    Texture,
    MapByUv,
    UnwrapObject,
    ApplyModifiers,
    PinTop,
    PinChosen,
    Unpin,
    KeepPhysics,
    CreateUvs,
    Unwrap,
    UvsFromView,
    FitUvs,
    Close,
    ExportSequence,
    Rename,
    Search,
    Hide,
    ShowAll,
    Show,
    SelectAll,
    Look,
    Focus,
    Play,
    InsertKey,
    Brush,
    Paint,
    Flat,
    ApplyScale,
    Split,
    Solid,
    Link,
    Relink,
    Unlink,
    ApplyLinks,
    Nodes,
    GrowHair,
    Shave,
    HairAll,
    HairChosen,
    Comb,
    Uncomb,
    GrowSwarm,
    StopSwarm,
    SwarmPiece,
    GrowClones,
    StopClones,
    CloneOnto,
    CloneField,
    FreeClones,
    Letters,
    FocusOn,
    Shatter,
    AddCurve,
    AddKnot,
    RemoveKnot,
    RoundKnots,
    Ride,
    RideCamera,
    KeyMaterial,
    StopMaterial,
    KeyWorld,
    StopWorld,
    CloneAlong,
    Watery,
    OpenSound,
    OpenClip,
    AddTitle,
    AddCard,
    Style,
    Shelf,
    Settings,
    Magnet,
    Group,
    Adopt,
    Release,
    Children,
    Welcome,
    Begin,
    Recent,
    Rescue,
    Copy,
    Cut,
    Paste,
    KeepMaterial,
    DropMaterial,
    Ring,
    Walk,
    ExportGame,
    Code,
    WriteScript,
    DropScript,
    Reduce,
    Remesh,
    Spread,
    Soft,
    Relax,
    Flip,
    Outward,
    Separate,
    Drop,
    Fit,
}

fn water() -> Material {
    Material { color: [0.8, 0.93, 1.0], glass: 1.0, ior: 1.33, roughness: 0.0, ..Material::default() }
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
pub(super) struct Act {
    pub order: Order,
    pub value: u32,
}

#[derive(Clone, Copy)]
#[repr(C)]
pub(super) struct Text {
    bytes: *const u8,
    len: usize,
}

impl Text {
    pub const NONE: Text = Text { bytes: null(), len: 0 };

    /// Lo que dice.
    ///
    /// # Safety
    /// Tiene que ser UTF-8 escrito en el propio programa, que nunca se libera.
    pub unsafe fn stay(self) -> &'static str {
        if self.len == 0 {
            return "";
        }
        // SAFETY: lo asegura quien llama.
        unsafe { std::str::from_utf8_unchecked(std::slice::from_raw_parts(self.bytes, self.len)) }
    }
}

impl Default for Text {
    fn default() -> Self {
        Text::NONE
    }
}

impl From<&str> for Text {
    fn from(text: &str) -> Text {
        Text { bytes: text.as_ptr(), len: text.len() }
    }
}

/// En qué está el editor.
#[repr(C)]
struct Given {
    document: *const Document,
    gap: i32,
    /// Objetos, edición, escultura, esqueleto o peinado.
    mode: u32,
    element: u32,
    tool: u32,
    task: u32,
    bone: u32,
    live: bool,
    denoise: bool,
    timeline: bool,
    /// Qué nodos se ven, desde 1, o 0.
    nodes: u8,
    boxing: bool,
    flat: bool,
    split: bool,
    side: bool,
    shelf: bool,
    style: u32,
    magnet: bool,
    /// El código, a la vista.
    code: bool,
    /// Lo que se mueve se lleva lo de alrededor.
    soft: bool,
}

/// Página del panel derecho.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(u32)]
#[allow(dead_code)] // las cambia el núcleo
pub(super) enum Tab {
    #[default]
    Object,
    Material,
    Modifiers,
    Clones,
    Hair,
    Particles,
    Physics,
    Play,
    World,
}

/// Cuadro del panel que muestra la imagen con las caras encima.
#[derive(Default)]
#[repr(C)]
pub(super) struct Map {
    /// Dónde está; vacío si no se muestra.
    pub rect: Rect,
    /// Pasos de rueda sin aplicar.
    pub wheel: f32,
    center: [f32; 2],
    scale: [f32; 2],
}

/// Menú abierto. Los demás los abre el núcleo desde la barra.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(u32)]
#[allow(dead_code)]
pub(super) enum Menu {
    #[default]
    None,
    File,
    Change,
    Add,
    Act,
    View,
    Context,
    Search,
    Settings,
    Welcome,
    Ring,
    Play,
}

/// Lo que se agarra en la vista para transformar lo elegido.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(u32)]
#[allow(dead_code)]
pub(super) enum Handle {
    None,
    #[default]
    Move,
    Rotate,
    Scale,
}

/// Lo que recuerda la interfaz fuera de sus paneles. Lo cambia el núcleo.
#[repr(C)]
pub(super) struct Shell {
    pub menu: Menu,
    fresh: bool,
    accept: bool,
    at: [i32; 2],
    pub chosen: u32,
    step: i32,
    pub handle: Handle,
    pub words: Words,
    /// Objeto al que se le cambia el nombre, o `NONE`.
    naming: u32,
    pointer: u32,
    tip: Text,
    tip_keys: Text,
    tip_at: Rect,
    tip_below: bool,
    /// Lo que se busca en la lista de objetos, y si se está escribiendo.
    pub filter: Words,
    pub filtering: bool,
}

impl Default for Shell {
    fn default() -> Self {
        Shell {
            menu: Menu::None,
            fresh: false,
            accept: false,
            at: [0; 2],
            chosen: 0,
            step: 0,
            handle: Handle::Move,
            words: Words::default(),
            naming: NONE,
            pointer: 0,
            tip: Text::NONE,
            tip_keys: Text::NONE,
            tip_at: Rect::default(),
            tip_below: false,
            filter: Words::default(),
            filtering: false,
        }
    }
}

impl Shell {
    pub fn is_open(&self) -> bool {
        self.menu != Menu::None
    }

    pub fn open(&mut self, menu: Menu, (x, y): (i32, i32)) {
        // SAFETY: es la misma estructura en los dos lados.
        unsafe { edilpir_menu_open(self, menu, &[x, y]) };
    }

    /// Tecla para el menú abierto.
    pub fn key(&mut self, key: Key) {
        // SAFETY: como en `open`.
        unsafe { edilpir_menu_key(self, edilpir_ui::code(key)) };
    }

    /// Tecla para lo que se busca en la lista.
    pub fn filter_key(&mut self, key: Key) {
        // SAFETY: como en `open`.
        unsafe { edilpir_filter_key(self, edilpir_ui::code(key)) };
    }

    pub fn naming(&self) -> Option<ObjectId> {
        (self.naming != NONE).then_some(ObjectId(self.naming))
    }

    pub fn name(&mut self, object: Option<(ObjectId, &str)>) {
        self.naming = object.map_or(NONE, |(id, _)| id.0);
        self.words = Words::new(object.map_or("", |(_, name)| name));
    }

    /// Lo que solo vale para un fotograma.
    pub fn begin(&mut self) {
        (self.pointer, self.tip, self.tip_keys) = (0, Text::NONE, Text::NONE);
    }

    pub fn pointer(&self) -> Pointer {
        [Pointer::Arrow, Pointer::Wide, Pointer::Tall, Pointer::Text][self.pointer.min(3) as usize]
    }
}

/// La vista y lo que se puede agarrar en ella.
#[repr(C)]
pub(super) struct Look {
    camera: edilpir_kernels::view::Camera,
    area: Rect,
    pivot: [f32; 3],
    handle: Handle,
    text: f32,
    mouse: [i32; 2],
    /// Si tiene la bola de ejes.
    turns: bool,
    /// Cómo se ve, por su sitio en los botones.
    style: u32,
}

/// Lo que recuerda el panel. Lo cambia el núcleo.
#[repr(C)]
pub(super) struct Side {
    pub tab: Tab,
    /// Primer objeto de la lista.
    pub scroll: u32,
    exact: f32,
    pub map: Map,
    /// Pasos de rueda sin aplicar.
    pub wheel: f32,
    /// Ancho del panel, en alturas de letra.
    pub width: f32,
    list: f32,
    offset: f32,
    tall: f32,
    closed: u64,
    last: u32,
    named: u32,
    pub breaking: Breaking,
    /// Los pedazos aguantan hasta que algo les da.
    pub held: bool,
    /// De cada cien triángulos, cuántos quedan al reducir; y cuadrados a lo largo al rehacer.
    pub keep: u32,
    pub cells: u32,
    /// Punto elegido de una curva, o `NONE`.
    pub knot: u32,
    /// Los que tienen plegados a sus hijos, con uno de más; cero es un sitio libre.
    folded: [u32; 32],
    /// El que se arrastra por la lista, con uno de más, y dónde se agarró.
    grabbed: u32,
    grabbed_at: [i32; 2],
}

impl Default for Side {
    fn default() -> Self {
        Side {
            tab: Tab::Object,
            scroll: 0,
            exact: 0.0,
            map: Map::default(),
            wheel: 0.0,
            width: 18.0,
            list: 11.5,
            offset: 0.0,
            tall: 0.0,
            closed: 0,
            last: NONE,
            named: NONE,
            breaking: Breaking::default(),
            held: true,
            keep: 50,
            cells: 64,
            knot: NONE,
            folded: [0; 32],
            grabbed: 0,
            grabbed_at: [0; 2],
        }
    }
}

#[repr(C)]
struct Level {
    width: usize,
    height: usize,
    pixels: *const u32,
}

/// Lo que el núcleo no puede leer en el documento.
#[repr(C)]
struct Known {
    selected: usize,
    vertices: usize,
    triangles: usize,
    shown: usize,
    /// Lo que hay que separar las copias para que no se toquen.
    span: f32,
    /// Piezas que lo cortan sin aplicar.
    cutters: usize,
    maps: [Text; 3],
    pinned: usize,
    /// Sin empezar, calculada, calculándose o con un fallo.
    simulation: u32,
    ready: u32,
    wrong: Text,
    faces: usize,
    has_uvs: bool,
    low: [f32; 2],
    high: [f32; 2],
    lines: *const [[f32; 2]; 2],
    line_count: usize,
    levels: *const Level,
    level_count: usize,
    ball: *const u32,
    ball_side: i32,
}

/// Valores cambiados. Cada uno vale si está su marca.
#[repr(C)]
struct Edit {
    act: Act,
    pick: bool,
    add: bool,
    picked: u32,

    object: bool,
    smooth: bool,
    /// Imagen que hay que quitar, o `NONE`.
    remove: u32,
    transform: Transform,
    material: Material,
    physics: Physics,
    role: Role,

    modify: bool,
    modifiers: Modifiers,

    comb: bool,
    hair: Hair,

    flow: bool,
    swarm: Swarm,

    crowd: bool,
    clones: Clones,

    write: bool,
    letters: Letters,

    trace: bool,
    curve: Curve,
    /// El punto elegido, si lo hay.
    knot: Knot,

    sky: bool,
    world: World,

    turn: bool,
    turned: Vec3,

    place: bool,
    placing: uv::Placing,
}

#[repr(C)]
struct Status {
    message: Text,
    typed: Text,
    axis: u32,
    segments: u32,
    reach: f32,
    knife: u32,
    through: bool,
    started: bool,
    over_map: bool,
    over_strip: bool,
    over_nodes: bool,
    curves: bool,
    /// De qué se informa a la derecha: una de las constantes de `state`.
    what: u32,
    counts: [u64; 2],
    level: Text,
    elapsed: f32,
    done: f32,
}

// El documento y sus valores son estructuras del núcleo (`scene.zig`).
#[allow(improper_ctypes)]
unsafe extern "C" {
    fn edilpir_menu_open(shell: *mut Shell, menu: Menu, at: *const [i32; 2]);
    fn edilpir_filter_key(shell: *mut Shell, code: u32);
    fn edilpir_menu_key(shell: *mut Shell, code: u32);
    fn edilpir_popups(ui: *mut c_void, given: *const Given, shell: *mut Shell, taste: *mut Taste, page: *mut Page, act: *mut Act);
    fn edilpir_style_hit(look: *const Look) -> u32;
    fn edilpir_gizmo_hit(look: *const Look) -> u32;
    fn edilpir_ball_hit(look: *const Look) -> u32;
    fn edilpir_view_overlay(ui: *mut c_void, look: *const Look, shell: *mut Shell, name: *const Text, figures: *const Text, what: *const Text);
    fn edilpir_top_bar(
        ui: *mut c_void,
        r: *const Rect,
        given: *const Given,
        shell: *mut Shell,
        act: *mut Act,
    );
    fn edilpir_tool_bar(
        ui: *mut c_void,
        r: *const Rect,
        given: *const Given,
        shell: *mut Shell,
        brush: *mut Brush,
        joints: *mut skeleton::Settings,
        act: *mut Act,
    );
    fn edilpir_side_panel(
        ui: *mut c_void,
        r: *const Rect,
        given: *const Given,
        known: *const Known,
        shell: *mut Shell,
        state: *mut Side,
        brush: *mut Brush,
        joints: *mut skeleton::Settings,
        edit: *mut Edit,
    );
    fn edilpir_spread_material(old: *const Material, new: *const Material, to: *mut Material);
    fn edilpir_spread_physics(old: *const Physics, new: *const Physics, to: *mut Physics);
    fn edilpir_spread_modifiers(old: *const Modifiers, new: *const Modifiers, to: *mut Modifiers);
    fn edilpir_spread_hair(old: *const Hair, new: *const Hair, to: *mut Hair);
    fn edilpir_spread_swarm(old: *const Swarm, new: *const Swarm, to: *mut Swarm);
    fn edilpir_spread_clones(old: *const Clones, new: *const Clones, to: *mut Clones);
    fn edilpir_spread_letters(old: *const Letters, new: *const Letters, to: *mut Letters);
    fn edilpir_spread_curve(old: *const Curve, new: *const Curve, to: *mut Curve);
    fn edilpir_status_bar(ui: *mut c_void, r: *const Rect, given: *const Given, status: *const Status);
}

impl Editor {
    fn given(&self, gap: i32) -> Given {
        let skeleton = self.skeleton.as_ref();
        Given {
            document: &self.document,
            gap,
            mode: match (&self.edit, &self.sculpt, skeleton) {
                (Some(_), ..) => 1,
                (_, Some(_), _) => 2,
                (.., Some(_)) => 3,
                _ if self.combing.is_some() => 4,
                _ => 0,
            },
            element: self.edit.as_ref().map_or(0, |e| e.mode as u32),
            tool: self.modal.as_ref().map_or(NONE, |m| m.tool as u32),
            task: skeleton.map_or(0, |s| s.task as u32),
            bone: skeleton.and_then(|s| s.chosen).map_or(NONE, |j| j.bone() as u32),
            live: self.is_live,
            denoise: self.live.denoise,
            timeline: self.strip.open,
            nodes: self.graph.shown(),
            boxing: self.box_armed,
            flat: self.main_orbit().is_flat(),
            split: self.panes.is_split(),
            side: self.panes.is_side(),
            shelf: self.shelf.open,
            style: self.style as u32,
            magnet: self.magnet,
            code: self.code.open,
            soft: self.pull.on,
        }
    }

    // En lo que sigue, las estructuras son las mismas en los dos lados, y lo que hay
    // detrás de sus punteros vive y no cambia mientras dura la llamada.

    pub(super) fn top_bar(&mut self, ui: &mut Ui, r: Rect, gap: i32) -> Option<Request> {
        let (given, mut act) = (self.given(gap), Act::default());
        let shell = &mut self.shell;
        // SAFETY: véase la nota de este bloque.
        ui.native(|ui| unsafe { edilpir_top_bar(ui, &r, &given, shell, &mut act) });
        self.obey(act)
    }

    /// El menú abierto o la explicación de un botón, encima de todo lo demás.
    /// Devuelve también si queda algo por dibujar.
    pub(super) fn popups(&mut self, ui: &mut Ui, gap: i32) -> (bool, Option<Request>) {
        let (mut page, again) = self.page(ui.font.height, (ui.canvas.width(), ui.canvas.height()));
        let (given, mut act) = (self.given(gap), Act::default());
        let (shell, taste) = (&mut self.shell, &mut self.taste);
        // SAFETY: véase la nota de este bloque.
        ui.native(|ui| unsafe { edilpir_popups(ui, &given, shell, taste, &mut page, &mut act) });
        self.start.always = page.always;
        (again, self.obey(act))
    }

    fn look(&self) -> Look {
        // Lo elegido ha podido cambiar desde que se dibujó.
        let any = self.edit.as_ref().map_or(self.document.selection().is_some(), |e| !e.is_empty());
        let busy = !any || self.modal.is_some() || self.is_shaping() || self.strip.is_playing();
        Look {
            camera: native(&self.orbit.camera()),
            area: self.area,
            pivot: self.pivot.unwrap_or(Vec3::ZERO).to_array(),
            handle: if busy || self.pivot.is_none() { Handle::None } else { self.shell.handle },
            text: self.font.height as f32,
            mouse: self.input.mouse,
            turns: !self.panes.is_side(),
            style: if self.is_live { 3 } else { [1, 2, 0][self.style as usize] },
        }
    }

    /// Lo que se agarraría ahora en la vista: con qué se transforma y en qué eje.
    pub(super) fn grip(&self) -> Option<(Tool, Axis)> {
        let look = self.look();
        // SAFETY: solo lee `look`.
        let part = unsafe { edilpir_gizmo_hit(&look) };
        let tool = match look.handle {
            Handle::None => return None,
            Handle::Move => Tool::Move,
            Handle::Rotate => Tool::Rotate,
            Handle::Scale => Tool::Scale,
        };
        match part {
            0 => None,
            i @ 1..=3 => Some((tool, Axis::World(i as usize - 1))),
            _ => Some((tool, Axis::Free)),
        }
    }

    /// Si el ratón está en los botones de cómo se ve la escena, pulsa el que haya debajo.
    pub(super) fn choose_style(&mut self) -> bool {
        // SAFETY: solo lee lo que se le da.
        match unsafe { edilpir_style_hit(&self.look()) } {
            0 => return false,
            4 => self.is_live = true,
            i => self.set_style([Style::Wire, Style::Solid, Style::Material][i as usize - 1]),
        }
        true
    }

    /// Deja el render, si se estaba viendo.
    pub(super) fn set_style(&mut self, style: Style) {
        (self.style, self.is_live) = (style, false);
    }

    /// Qué hay bajo el ratón en la bola de ejes: nada, ella misma o la vista de una punta.
    pub(super) fn ball(&self) -> Option<Option<Standpoint>> {
        // SAFETY: solo lee lo que se le da.
        match unsafe { edilpir_ball_hit(&self.look()) } {
            0 => None,
            1 => Some(None),
            // Las puntas son X, -X, Y, -Y, Z y -Z.
            tip => Some(Some([2, 3, 4, 5, 0, 1].map(|i| STANDPOINTS[i])[tip as usize - 2])),
        }
    }

    /// Lo que se dibuja sobre la escena: qué se ve y con qué se puede transformar.
    /// Lo que tiene la escena: objetos, vértices, caras y triángulos de lo que se ve.
    fn figures(&self) -> String {
        let scene = &self.document.scene;
        let (mut vertices, mut faces, mut triangles) = (0, 0, 0);
        for object in scene.objects.iter().filter(|o| !o.hidden) {
            let mesh = &object.mesh;
            vertices += mesh.positions().len();
            faces += mesh.face_count();
            triangles += mesh.triangles().len();
        }
        let chosen = self.document.selected().len();
        let split = |n: usize| {
            // De tres en tres, para que se lean.
            let digits = n.to_string();
            let mut out = String::new();
            for (i, c) in digits.chars().enumerate() {
                if i > 0 && (digits.len() - i).is_multiple_of(3) {
                    out.push(' ');
                }
                out.push(c);
            }
            out
        };
        let edit = self.edit.as_ref().map_or(String::new(), |e| format!("{} elegidos de ", split(e.vertices().len())));
        format!("Objetos {chosen}/{} · Vértices {edit}{} · Caras {} · Triángulos {}", scene.objects.len(), split(vertices), split(faces), split(triangles))
    }

    pub(super) fn view_overlay(&mut self, ui: &mut Ui, active: bool) {
        let mut look = self.look();
        // La letra está prestada a la interfaz mientras se dibuja.
        look.text = ui.font.height as f32;
        // Con algo en uso, o un menú encima, nada se enciende al pasar.
        if self.press.is_some() || self.shell.is_open() || ui.input.is_dragging() {
            look.mouse = [i32::MIN / 2; 2];
        }
        let object = self.document.selection().and_then(|id| self.document.scene.get(id));
        let mut name = object.map_or(String::new(), |o| o.name.to_string());
        if self.strip.open {
            name = format!("({}) {name}", self.now());
        }
        let what = self.modal.as_ref().filter(|_| active).and_then(|m| self.said(m)).unwrap_or_default();
        let figures = if self.taste.figures && !self.panes.is_side() { self.figures() } else { String::new() };
        let (name, what, figures) = (Text::from(name.as_str()), Text::from(what.as_str()), Text::from(figures.as_str()));
        // SAFETY: véase la nota de este bloque; los textos viven hasta el final.
        let shell = &mut self.shell;
        ui.native(|ui| unsafe { edilpir_view_overlay(ui, &look, shell, &name, &figures, &what) });
    }

    /// Cuánto se lleva transformado.
    fn said(&self, modal: &Modal) -> Option<String> {
        let motion = self.motion(modal)?;
        let [x, y, z] = motion.vector;
        let one = |i: usize| format!("{} {:.3}", ["X", "Y", "Z"][i], motion.vector[i]);
        Some(match (motion.kind, modal.axis) {
            (MotionKind::Move, Axis::World(i)) => format!("Mover {}", one(i)),
            (MotionKind::Move, _) => format!("Mover X {x:.3}  Y {y:.3}  Z {z:.3}"),
            (MotionKind::Rotate, _) => format!("Rotar {:.1}°", motion.amount.to_degrees()),
            (MotionKind::Scale, Axis::World(i)) => format!("Escalar {}", one(i)),
            (MotionKind::Scale, _) => format!("Escalar {x:.3}"),
            (MotionKind::Amount, _) => format!("{:.3}", motion.amount),
        })
    }

    pub(super) fn tool_bar(&mut self, ui: &mut Ui, r: Rect, gap: i32) {
        let (given, mut act) = (self.given(gap), Act::default());
        let (shell, brush, joints) = (&mut self.shell, &mut self.brush, &mut self.joints);
        // SAFETY: véase la nota de este bloque.
        ui.native(|ui| unsafe { edilpir_tool_bar(ui, &r, &given, shell, brush, joints, &mut act) });
        self.obey(act);
    }

    pub(super) fn side_panel(&mut self, ui: &mut Ui, r: Rect, gap: i32) -> Option<Request> {
        let given = self.given(gap);
        let object = self.document.selection().and_then(|id| self.document.scene.share(id));
        let mut known = Known {
            selected: self.document.selected().len(),
            vertices: 0,
            triangles: 0,
            shown: 0,
            span: 1.0,
            cutters: 0,
            maps: [Text::NONE; 3],
            pinned: 0,
            simulation: 0,
            ready: 0,
            wrong: Text::NONE,
            faces: 0,
            has_uvs: false,
            low: [0.0; 2],
            high: [0.0; 2],
            lines: null(),
            line_count: 0,
            levels: null(),
            level_count: 0,
            ball: null(),
            ball_side: 0,
        };
        // Lo que sigue tiene que vivir hasta después de la llamada. La página puede
        // cambiar en ella, y entonces lo suyo se ve en el fotograma siguiente.
        let (mut wrong, mut levels, mut lines) = (None, Vec::new(), Vec::new());
        let mut ball = Vec::new();
        if let Some(o) = &object {
            let base = o.base();
            (known.vertices, known.triangles) = (base.positions().len(), base.triangles().len());
            known.shown = o.mesh.triangles().len();
            known.span = span(o);
            known.cutters = self.document.scene.cutters(o.id).len();
            known.maps = o.maps.all().map(|m| m.as_ref().map_or(Text::NONE, |t| t.name.as_str().into()));
            if self.side.tab == Tab::Material {
                (ball, known.ball_side) = self.ball_of(o, ui.font.height);
                known.ball = ball.as_ptr();
            }
            if self.side.tab == Tab::Physics {
                known.pinned = o.pinned().len();
                (known.simulation, known.ready, wrong) = self.simulation();
                known.wrong = wrong.as_deref().map_or(Text::NONE, Text::from);
            }
            if self.side.tab == Tab::Object
                && let Some(edit) = &self.edit
            {
                known.has_uvs = edit.mesh.has_uvs();
                known.faces = edit.faces().len();
                if known.has_uvs {
                    let faces = edit.faces_or_all();
                    (known.low, known.high) = uv::bounds(&edit.mesh, faces);
                    lines = uv::outlines(&edit.mesh, faces);
                }
                if let Some(image) = o.texture.as_ref().filter(|_| o.material.pattern == Pattern::Image) {
                    let level = |l: &(usize, usize, Vec<u32>)| Level { width: l.0, height: l.1, pixels: l.2.as_ptr() };
                    levels = image.levels.iter().map(level).collect();
                }
            }
        }
        (known.lines, known.line_count) = (lines.as_ptr(), lines.len());
        (known.levels, known.level_count) = (levels.as_ptr(), levels.len());
        let mut edit = std::mem::MaybeUninit::<Edit>::uninit();
        let (shell, side) = (&mut self.shell, &mut self.side);
        let (brush, joints) = (&mut self.brush, &mut self.joints);
        ui.native(|ui| {
            // SAFETY: véase la nota de este bloque; `edit` solo se escribe.
            unsafe { edilpir_side_panel(ui, &r, &given, &known, shell, side, brush, joints, edit.as_mut_ptr()) }
        });
        drop((wrong, ball));
        // SAFETY: `None` es el nulo de todos los tipos que contiene, y el núcleo ha
        // escrito lo demás: sin objeto, los valores de ninguno, que no se leen.
        let edit = unsafe { edit.assume_init() };
        self.apply_side(&edit, object)
    }

    /// Cómo va la simulación: qué se enseña de ella, cuántos fotogramas hay y el fallo.
    fn simulation(&self) -> (u32, u32, Option<String>) {
        let Some(bake) = self.physics.bake() else { return (0, 0, None) };
        match bake.error() {
            Some(error) => (3, 0, Some(error)),
            None if self.now() == 0 => (0, 0, None),
            None => (if bake.is_done() { 1 } else { 2 }, bake.ready(), None),
        }
    }

    /// Aplica al documento lo que se ha hecho en el panel.
    fn apply_side(&mut self, edit: &Edit, object: Option<Shared>) -> Option<Request> {
        if edit.pick && edit.add {
            self.document.toggle(ObjectId(edit.picked));
        } else if edit.pick {
            self.document.select(Some(ObjectId(edit.picked)));
        }
        let mut scene: Option<Scene> = None;
        let changes = matches!(
            edit.act.order,
            Order::MapByUv
                | Order::UnwrapObject
                | Order::ApplyModifiers
                | Order::PinTop
                | Order::PinChosen
                | Order::Unpin
                | Order::KeepPhysics
                | Order::Watery
                | Order::Shave
                | Order::HairAll
                | Order::HairChosen
                | Order::Uncomb
                | Order::StopSwarm
                | Order::SwarmPiece
                | Order::StopClones
                | Order::CloneOnto
                | Order::CloneAlong
                | Order::CloneField
        );
        if let Some(mut own) = object
            && (edit.values() || edit.turn || edit.place || changes || edit.act.order == Order::CreateUvs)
        {
            let (id, old) = (own.id, own.clone());
            let target = Shared::make_mut(&mut own);
            if (edit.values() || changes) && self.change(target, edit) {
                let mut edited = self.document.scene.clone();
                if let Some(old) = edited.objects.iter_mut().find(|o| o.id == id) {
                    if old.transform != target.transform {
                        target.place(target.transform, self.now());
                    }
                    *old = own;
                }
                // Lo que ha cambiado en uno cambia también en los demás elegidos.
                let ids = self.document.selected();
                for other in edited.objects.iter_mut().filter(|o| o.id != id && ids.contains(&o.id)) {
                    self.follow(&old, edit, Shared::make_mut(other));
                }
                scene = Some(edited);
            } else if edit.turn {
                self.turn_bone(id, edit.turned);
            } else {
                if edit.place {
                    self.edit_uvs(|mesh, faces| uv::place(mesh, faces, &edit.placing));
                }
                if edit.act.order == Order::CreateUvs {
                    self.create_uvs(id);
                }
            }
        }
        if edit.sky {
            let now = self.now();
            scene.get_or_insert_with(|| self.document.scene.clone()).set_world(edit.world, now);
        }
        if let Some(scene) = scene {
            self.begin_change();
            self.document.scene = scene;
        }
        match edit.act.order {
            Order::Unwrap => self.edit_uvs(|mesh, faces| mesh.unwrap(faces, UNWRAPS[edit.act.value as usize])),
            // Al llegar al panel se ha pasado por otras vistas.
            Order::UvsFromView => self.in_main(Editor::project_uvs),
            Order::FitUvs => self.edit_uvs(uv::fit),
            _ => return self.obey(edit.act),
        }
        None
    }

    /// Lleva a otro objeto elegido lo que el panel ha cambiado en `old`.
    fn follow(&mut self, old: &Object, edit: &Edit, to: &mut Object) {
        // SAFETY: son las mismas estructuras en los dos lados, y solo se escribe en la última.
        unsafe {
            if edit.object {
                let mut material = to.material;
                edilpir_spread_material(&old.material, &edit.material, &mut material);
                if material != to.material {
                    to.paint(material, self.now());
                }
                edilpir_spread_physics(&old.physics, &edit.physics, &mut to.physics);
                if edit.role != old.role {
                    to.role = edit.role;
                }
            }
            if edit.modify {
                let mut new = *to.modifiers();
                edilpir_spread_modifiers(old.modifiers(), &edit.modifiers, &mut new);
                if let Err(error) = to.set_modifiers(new) {
                    self.message = error;
                }
            }
            if let (true, Some(old), Some(mut new)) = (edit.comb, old.hair(), to.hair().copied()) {
                edilpir_spread_hair(old, &edit.hair, &mut new);
                to.set_hair(Some(new));
            }
            if let (true, Some(old), Some(mut new)) = (edit.flow, old.swarm(), to.swarm().copied()) {
                edilpir_spread_swarm(old, &edit.swarm, &mut new);
                to.set_swarm(Some(new));
            }
            if let (true, Some(old), Some(mut new)) = (edit.crowd, old.clones(), to.clones().copied()) {
                edilpir_spread_clones(old, &edit.clones, &mut new);
                to.set_clones(Some(new));
            }
            if let (true, Some(old), Some(mut new)) = (edit.write, old.letters(), to.letters().copied()) {
                edilpir_spread_letters(old, &edit.letters, &mut new);
                self.write(to, new);
            }
            if let (true, Some((old, _)), Some((new, knots))) = (edit.trace, old.curve(), to.curve()) {
                let (mut new, knots) = (*new, knots.to_vec());
                edilpir_spread_curve(old, &edit.curve, &mut new);
                if let Err(error) = to.set_curve(new, knots) {
                    self.message = error;
                }
            }
        }
        if (edit.object || edit.modify) && old.smooth != edit.smooth {
            to.smooth = edit.smooth;
        }
        if edit.object {
            unmap(to, edit.remove);
        }
        if edit.act.order == Order::KeepPhysics && to.physics.kind != PhysicsKind::None {
            self.keep_physics(to);
        }
        if edit.act.order == Order::Watery {
            to.paint(water(), self.now());
        }
    }

    /// Rehace un texto. Devuelve si se ha podido.
    pub(super) fn write(&mut self, object: &mut Object, letters: Letters) -> bool {
        let font = edilpir_platform::font_file().ok_or_else(|| "no hay ninguna letra TrueType instalada".to_owned());
        match font.and_then(|font| object.set_letters(font, letters)) {
            Ok(()) => true,
            Err(error) => {
                self.message = error;
                false
            }
        }
    }

    /// Cambia un objeto como diga el panel. Devuelve si ha quedado distinto.
    fn change(&mut self, object: &mut Object, edit: &Edit) -> bool {
        let mut changed = edit.object;
        if edit.object {
            object.transform = edit.transform;
            if object.material != edit.material {
                object.paint(edit.material, self.now());
            }
            (object.physics, object.role, object.smooth) = (edit.physics, edit.role, edit.smooth);
            unmap(object, edit.remove);
        }
        if edit.modify {
            match object.set_modifiers(edit.modifiers) {
                Ok(()) => (object.smooth, changed) = (edit.smooth, true),
                Err(error) => self.message = error,
            }
        }
        if edit.comb {
            object.set_hair(Some(edit.hair));
            changed = true;
        }
        if edit.flow {
            object.set_swarm(Some(edit.swarm));
            changed = true;
        }
        if edit.crowd {
            object.set_clones(Some(edit.clones));
            changed = true;
        }
        if edit.write {
            changed |= self.write(object, edit.letters);
        }
        if edit.trace && let Some((_, knots)) = object.curve() {
            let mut knots = knots.to_vec();
            if let Some(knot) = knots.get_mut(self.side.knot as usize) {
                *knot = edit.knot;
            }
            match object.set_curve(edit.curve, knots) {
                Ok(()) => changed = true,
                Err(error) => self.message = error,
            }
        }
        match edit.act.order {
            Order::Shave => {
                object.set_hair(None);
                changed = true;
            }
            Order::Uncomb if !object.is_combed() => self.message = "No hay nada peinado a mano".into(),
            Order::Uncomb => {
                object.uncomb();
                changed = true;
            }
            Order::StopSwarm => {
                object.set_swarm(None);
                changed = true;
            }
            Order::SwarmPiece => {
                let other = self.document.selected().into_iter().filter(|&id| id != object.id).min();
                if let (Some(other), Some(swarm)) = (other, object.swarm()) {
                    object.set_swarm(Some(swarm.with_shape(SwarmShape::Piece, other.0)));
                    changed = true;
                } else {
                    self.message = "Elige primero el objeto que se repite y, con Mayús, este; y vuelve a pulsar Objeto".into();
                }
            }
            Order::StopClones => {
                object.set_clones(None);
                changed = true;
            }
            Order::CloneOnto | Order::CloneAlong | Order::CloneField => {
                let other = self.document.selected().into_iter().filter(|&id| id != object.id).min();
                let (Some(other), Some(old)) = (other, object.clones().copied()) else {
                    self.message = "Elige primero el otro objeto y, con Mayús, este; y vuelve a pulsar".into();
                    return changed;
                };
                let curved = |id| self.document.scene.get(id).is_some_and(|o| o.curve().is_some());
                if edit.act.order == Order::CloneAlong && !curved(other) {
                    self.message = "Lo otro que has elegido no es una curva: añade una con Mayús + A".into();
                    return changed;
                }
                let new = if edit.act.order == Order::CloneAlong {
                    let count = if old.way == Clones::ALONG { old.total() } else { 20 };
                    Clones { way: Clones::ALONG, onto: other.0, counts: [count as u32, 1, 1], gap: [old.gap[0], 0.0, old.gap[2]], laps: 0.0, ..old }
                } else if edit.act.order == Order::CloneOnto {
                    // Pegadas a él, y no a la altura de antes.
                    Clones { way: Clones::SURFACE, onto: other.0, counts: [old.total().max(100) as u32, 1, 1], gap: [old.gap[0], 0.0, old.gap[2]], ..old }
                } else {
                    // Que se note algo sin tener que tocar nada más.
                    let still = old.push == 0.0 && old.size == 1.0 && old.twist == 0.0;
                    let (size, reach) = if still { (0.0, span(object) * 3.0) } else { (old.size, old.reach) };
                    Clones { field: other.0, size, reach, ..old }
                };
                object.set_clones(Some(new));
                changed = true;
            }
            Order::HairAll => {
                object.set_scalp(&[]);
                changed = true;
            }
            Order::HairChosen => {
                if let Some(points) = self.chosen_points("Pulsa Tab, elige las caras en las que crece y vuelve a pulsar Selección") {
                    object.set_scalp(&points);
                    changed = true;
                }
            }
            Order::MapByUv | Order::UnwrapObject => {
                let how = (edit.act.order == Order::UnwrapObject).then(|| UNWRAPS[edit.act.value as usize]);
                match uv::map_object(object, how) {
                    Ok(()) => changed = true,
                    Err(error) => self.message = error,
                }
            }
            Order::ApplyModifiers => {
                object.apply_modifiers();
                self.edit = None; // puede ser demasiado grande para editarla
                changed = true;
            }
            Order::PinTop | Order::PinChosen | Order::Unpin => {
                if let Some(pins) = self.pins(object, edit.act.order) {
                    object.set_pins(&pins);
                    changed = true;
                }
            }
            Order::KeepPhysics => changed |= self.keep_physics(object),
            Order::Watery => {
                object.paint(water(), self.now());
                changed = true;
            }
            _ => {}
        }
        changed
    }

    /// Los puntos por los que se quiere sujetar una tela.
    fn pins(&mut self, object: &Object, order: Order) -> Option<Vec<Vec3>> {
        match order {
            Order::PinTop => Some(super::physics::upper(object)),
            Order::Unpin => Some(Vec::new()),
            _ => self.chosen_points("Pulsa Tab, elige los vértices que la sujetan y vuelve a pulsar Selección"),
        }
    }

    /// Los vértices elegidos en la malla que se edita. Si no hay, lo dice con `help`.
    fn chosen_points(&mut self, help: &str) -> Option<Vec<Vec3>> {
        let points = self.edit.as_ref().map(|e| e.vertices().iter().map(|&v| e.mesh.positions[v as usize]).collect());
        let points = points.filter(|p: &Vec<Vec3>| !p.is_empty());
        if points.is_none() {
            self.message = help.into();
        }
        points
    }

    /// Le pone pelo al objeto elegido y enseña sus ajustes.
    fn grow_hair(&mut self) {
        let Some(id) = self.document.selection() else {
            self.message = "Elige antes un objeto".into();
            return;
        };
        self.side.tab = Tab::Hair;
        if self.document.scene.get(id).is_some_and(|o| o.hair().is_some()) {
            return;
        }
        self.document.checkpoint();
        if let Some(object) = self.document.scene.get_mut(id) {
            object.set_hair(Some(object.fitting_hair()));
        }
    }

    /// Hace que el objeto elegido eche partículas y enseña sus ajustes.
    fn grow_swarm(&mut self) {
        let Some(id) = self.document.selection() else {
            self.message = "Elige antes un objeto".into();
            return;
        };
        self.side.tab = Tab::Particles;
        if self.document.scene.get(id).is_some_and(|o| o.swarm().is_some()) {
            return;
        }
        self.document.checkpoint();
        let to = self.document.scene.timeline.end.max(1) as f32;
        if let Some(object) = self.document.scene.get_mut(id) {
            object.set_swarm(Some(Swarm { to, ..Swarm::default() }));
        }
        self.message = "Pulsa Espacio para verlas moverse".into();
    }

    /// Repite el objeto elegido y enseña sus ajustes.
    fn grow_clones(&mut self) {
        let Some(id) = self.document.selection() else {
            self.message = "Elige antes un objeto".into();
            return;
        };
        self.side.tab = Tab::Clones;
        let Some(object) = self.document.scene.get(id).filter(|o| o.clones().is_none()) else { return };
        let gap = span(object);
        self.document.checkpoint();
        if let Some(object) = self.document.scene.get_mut(id) {
            object.set_clones(Some(Clones { gap: [gap; 3], radius: gap * 3.0, long: gap * 5.0, ..Clones::default() }));
        }
    }

    /// Cambia las copias por objetos sueltos, tal como se ven.
    fn free_clones(&mut self) {
        let Some(id) = self.document.selection() else { return };
        let count = self.document.scene.get(id).and_then(|o| o.clones()).map_or(0, |c| c.total());
        if count > MOST_FREE {
            self.message = format!("Son {count} copias; como objetos sueltos caben hasta {MOST_FREE}");
            return;
        }
        self.document.checkpoint();
        let new = self.document.scene.bake_clones(self.document.frame(), Some(id));
        self.message = format!("Objetos nuevos: {}", new.len());
        self.document.select_all(new);
    }

    /// Añade un texto, y se escribe a continuación.
    fn add_letters(&mut self) {
        let Some(font) = edilpir_platform::font_file() else {
            self.message = "No hay ninguna letra TrueType instalada".into();
            return;
        };
        self.document.checkpoint();
        match self.document.scene.add_letters(font, Letters::default(), "Texto") {
            Ok(id) => {
                self.document.select(Some(id));
                self.side.tab = Tab::Object;
                self.shell.name(Some((id, "")));
                self.message = "Escribe el texto y pulsa Intro".into();
            }
            Err(error) => {
                self.document.rollback();
                self.message = error;
            }
        }
    }

    /// Cambia lo elegido por sus pedazos, como diga el panel.
    fn shatter(&mut self) {
        let ids = self.document.selected();
        if ids.is_empty() {
            self.message = "Elige antes un objeto".into();
            return;
        }
        self.side.tab = Tab::Physics;
        let start = std::time::Instant::now();
        let eye = self.main_orbit().camera().eye;
        self.document.checkpoint();
        let mut new = Vec::new();
        for id in ids {
            let scene = &mut self.document.scene;
            let from = scene.get(id).and_then(|o| o.transform.matrix().inverse()).map_or(Vec3::ZERO, |m| m.point(eye));
            let how = Breaking { from: from.to_array(), ..self.side.breaking };
            match scene.shatter(id, &how, self.side.held, &self.pool) {
                Ok(pieces) => new.extend(pieces),
                Err(error) => {
                    self.document.rollback();
                    self.message = error;
                    return;
                }
            }
        }
        self.message = format!("{} pedazos en {:.0} ms. Pulsa Espacio para ver cómo se mueven", new.len(), start.elapsed().as_secs_f64() * 1e3);
        self.document.select_all(new);
    }

    /// Enfoca la cámara en el objeto elegido, esté donde esté en la imagen.
    fn focus_on(&mut self) {
        let camera = self.main_orbit().camera();
        let object = self.document.selection().and_then(|id| self.document.scene.get(id));
        let bounds = object.and_then(|o| Scene::bounds(self.document.scene.objects.iter().filter(|x| x.id == o.id)));
        let Some((low, high)) = bounds else {
            self.message = "Elige antes el objeto que tiene que salir nítido".into();
            return;
        };
        let away = ((low + high) * 0.5 - camera.eye).dot(camera.forward);
        if away <= 0.0 {
            self.message = "Ese objeto está detrás de la cámara".into();
            return;
        }
        self.document.checkpoint();
        let mut world = self.document.scene.world;
        world.lens.focus = away;
        self.document.scene.set_world(world, self.now());
    }

    /// Pone una clave con el material de lo elegido, o le quita todas.
    fn animate_material(&mut self, on: bool) {
        let (ids, frame) = (self.document.selected(), self.now());
        self.document.checkpoint();
        for object in self.document.scene.objects.iter_mut().filter(|o| ids.contains(&o.id)) {
            let object = Shared::make_mut(object);
            if on { object.key_material(frame) } else { object.tints = Default::default() }
        }
        if on {
            self.message = format!("Clave del material en el fotograma {frame}. Ve a otro y cambia lo que quieras");
        }
        self.show_strip();
    }

    fn show_strip(&mut self) {
        (self.strip.open, self.graph.open) = (true, false);
        self.close_code();
    }

    /// Pasa a objetos, edición, escultura, esqueleto o peinado.
    fn set_mode(&mut self, mode: u32) {
        let now = self.given(0).mode;
        match if mode == 0 { now } else { mode } {
            _ if mode == now => {}
            1 => self.toggle_edit(),
            2 => self.toggle_sculpt(),
            3 => self.toggle_skeleton(),
            4 => self.toggle_comb(),
            _ => {}
        }
    }

    /// Hace lo que se ha pedido con un botón.
    pub(super) fn obey(&mut self, act: Act) -> Option<Request> {
        match act.order {
            Order::New => return Some(Request::New),
            Order::Open => return Some(Request::Open),
            Order::OpenSound => return Some(Request::OpenSound),
            Order::OpenClip => return Some(Request::OpenClip),
            Order::AddTitle | Order::AddCard => self.add_plain_clip(act.order == Order::AddTitle),
            Order::Save => return Some(Request::Save),
            Order::SaveAs => return Some(Request::SaveAs),
            Order::ExportModel => return Some(Request::ExportModel),
            Order::ExportImage => return Some(Request::ExportImage),
            Order::Texture => {
                let slots = [Slot::Color, Slot::Relief, Slot::Roughness, Slot::Metallic];
                return Some(Request::OpenTexture(slots[act.value as usize]));
            }
            Order::Undo => self.step_history(true),
            Order::Redo => self.step_history(false),
            Order::Live => self.is_live = !self.is_live,
            Order::Style => self.set_style([Style::Solid, Style::Material, Style::Wire][act.value as usize]),
            Order::Shelf => self.shelf.open = !self.shelf.open,
            Order::Magnet => self.magnet = !self.magnet,
            Order::Group => self.group(),
            Order::Adopt => self.adopt((act.value != NONE).then_some(ObjectId(act.value))),
            Order::Release => self.release(),
            Order::Children => self.select_children(),
            Order::Settings => self.shell.open(Menu::Settings, (0, 0)),
            Order::Copy => {
                self.copy();
            }
            Order::Cut => self.cut_out(),
            Order::Paste => self.paste(),
            Order::Ring => self.shell.open(Menu::Ring, self.input.mouse()),
            Order::Walk => return self.start_game(),
            Order::Code => self.toggle_code(),
            Order::WriteScript => self.write_script(act.value),
            Order::DropScript => self.drop_script(),
            Order::Reduce => self.rebuild("Reducido", |mesh| mesh.reduced(mesh.triangles().len() * act.value as usize / 100)),
            Order::Remesh => self.rebuild("Rehecho", |mesh| mesh.remeshed(act.value)),
            Order::Spread => self.spread(super::Spread::ALL[act.value as usize]),
            Order::Soft => self.pull.on = !self.pull.on,
            Order::Relax => self.relax(),
            Order::Flip => self.flip(false),
            Order::Outward => self.flip(true),
            Order::Separate => self.separate(),
            Order::Drop => self.drop_down(),
            Order::Fit => self.fit_onto(),
            Order::KeepMaterial => self.keep_material(),
            Order::DropMaterial => self.drop_material(act.value),
            Order::Welcome => self.welcome(),
            Order::Begin => return Some(Request::Begin(act.value)),
            Order::Recent => return self.recent(act.value).map(Request::OpenPath),
            Order::Rescue if act.value == 0 => self.discard_rescue(),
            Order::Rescue => return Some(Request::Rescue),
            Order::Denoise => {
                self.live.denoise = !self.live.denoise;
                self.live.stale = true;
            }
            Order::Timeline => {
                self.strip.open = !self.strip.open;
                self.strip.stop();
                self.graph.open = false;
                self.close_code();
            }
            Order::Nodes => self.toggle_nodes(act.value),
            Order::GrowHair => self.grow_hair(),
            Order::GrowSwarm => self.grow_swarm(),
            Order::GrowClones => self.grow_clones(),
            Order::FreeClones => self.free_clones(),
            Order::Letters => self.add_letters(),
            Order::FocusOn => self.focus_on(),
            Order::Shatter => self.shatter(),
            Order::AddCurve => self.add_curve(act.value as usize),
            Order::AddKnot => self.add_knot(),
            Order::RemoveKnot => self.remove_knot(),
            Order::RoundKnots => self.round_knots(act.value),
            Order::Ride => self.ride(),
            Order::RideCamera => self.ride_camera(),
            Order::KeyMaterial | Order::StopMaterial => self.animate_material(act.order == Order::KeyMaterial),
            Order::KeyWorld | Order::StopWorld => {
                let frame = self.now();
                self.document.checkpoint();
                if act.order == Order::KeyWorld {
                    self.document.scene.key_world(frame);
                    self.message = format!("Clave del mundo en el fotograma {frame}. Ve a otro y cambia lo que quieras");
                } else {
                    self.document.scene.timeline.weather = Default::default();
                }
                self.show_strip();
            }
            Order::Box => self.box_armed = !self.box_armed,
            Order::Key => {
                self.edit_key(edilpir_ui::key(act.value));
            }
            Order::Tool => self.start_modal([Tool::Move, Tool::Rotate, Tool::Scale][act.value as usize]),
            Order::Shape => {
                let (name, mesh, smooth, height) = SHAPES[act.value as usize];
                self.add(name, mesh(), smooth, height);
            }
            Order::Mode => self.set_mode(act.value),
            Order::Duplicate => self.duplicate(),
            Order::Subdivide => self.subdivide(),
            Order::Delete => self.delete(),
            Order::Task => self.set_task([Task::Build, Task::Pose, Task::Paint][act.value as usize]),
            Order::KeyPose => self.key_pose(),
            Order::Rest => self.reset_pose(),
            Order::NewChain => self.new_chain(),
            Order::DeleteBone => self.delete_bone(),
            Order::Dynamic => self.toggle_dynamic(),
            Order::Bone => {
                if let Some(skeleton) = &mut self.skeleton {
                    skeleton.chosen = Some(Joint::Tail(act.value as usize));
                }
            }
            Order::ForgetWeights => self.forget_weights(),
            Order::Close => return Some(Request::Close),
            Order::ExportSequence => return Some(Request::ExportSequence),
            Order::ExportGame => return Some(Request::ExportGame),
            Order::Rename => {
                let id = if act.value == NONE { self.document.selection() } else { Some(ObjectId(act.value)) };
                self.start_naming(id);
            }
            Order::Search => self.shell.open(Menu::Search, (0, 0)),
            Order::Hide => self.hide(),
            Order::ShowAll => self.show_all(),
            Order::Show => self.show(ObjectId(act.value)),
            Order::SelectAll => self.select_all(),
            Order::Look => self.look_from(STANDPOINTS[act.value as usize]),
            Order::Flat => self.main_orbit_mut().toggle_flat(),
            Order::Split => self.toggle_split(),
            Order::Solid => self.combine(SOLIDS[act.value as usize]),
            Order::Link => self.link(SOLIDS[act.value as usize]),
            Order::Relink => self.relink(Some(SOLIDS[act.value as usize])),
            Order::Unlink => self.relink(None),
            Order::ApplyLinks => self.apply_links(),
            Order::ApplyScale => self.apply_scale(),
            Order::Focus => self.focus(),
            Order::Play => self.toggle_playback(),
            Order::InsertKey => self.insert_key(),
            Order::Brush => self.brush.kind = act.value,
            Order::Comb => self.brush.comb = act.value,
            Order::Paint => {
                self.joints.mode = [WeightMode::Add, WeightMode::Remove, WeightMode::Even][act.value as usize];
            }
            // El resto cambia un objeto o sus UV: lo hace `apply_side`.
            _ => {}
        }
        None
    }

    pub(super) fn status_bar(&mut self, ui: &mut Ui, r: Rect, gap: i32, elapsed: f32) {
        let mouse = self.input.mouse();
        let ((what, counts), done) = (self.state(), self.progress());
        let modal = self.modal.as_ref();
        let status = Status {
            message: self.message.as_str().into(),
            typed: modal.map_or(Text::NONE, |m| Text::from(&*m.typed)),
            axis: match modal.map(|m| m.axis) {
                Some(Axis::World(i)) => i as u32,
                Some(Axis::Along(_)) => 4,
                _ => 3,
            },
            segments: self.segments as u32,
            reach: modal.and_then(|m| m.reach()).unwrap_or(0.0),
            knife: self.knife.as_ref().map_or(0, |k| if k.start.is_some() { 1 } else { 2 }),
            through: self.knife.as_ref().is_some_and(|k| k.through),
            started: self.skeleton.as_ref().is_some_and(|s| s.is_started()),
            over_map: self.side.map.rect.contains(mouse),
            over_strip: self.strip.contains(mouse),
            over_nodes: self.graph.contains(mouse),
            curves: self.strip.panel.graph.open,
            what,
            counts,
            level: self.live.tracer.level().into(),
            elapsed,
            done,
        };
        let given = self.given(gap);
        // SAFETY: véase la nota de este bloque.
        ui.native(|ui| unsafe { edilpir_status_bar(ui, &r, &given, &status) });
    }

    /// De qué se informa, y las dos cantidades que se dicen.
    fn state(&self) -> (u32, [u64; 2]) {
        let two = |a: usize, b: usize| [a as u64, b as u64];
        let scene = &self.document.scene;
        if let Some(s) = &self.sequence {
            (0, two(s.frame() as usize + 1, s.count() as usize))
        } else if let Some(ready) = self.physics.pending() {
            (1, two(ready as usize, scene.timeline.end as usize + 1))
        } else if self.live.preparing {
            (2, [0; 2])
        } else if let Some(edit) = &self.edit {
            (3, two(edit.mesh.positions.len(), edit.mesh.faces.len()))
        } else if let Some(sculpt) = &self.sculpt {
            (4, two(sculpt.vertices(), 0))
        } else if self.skeleton.is_some() {
            let object = self.document.selection().and_then(|id| scene.get(id));
            (5, two(object.map_or(0, |o| o.bones().len()), 0))
        } else if self.is_live {
            (6, two(self.live.passes() as usize, MAX_PASSES as usize))
        } else {
            (7, two(scene.objects.iter().map(|o| o.mesh.triangles().len() * o.clones().map_or(1, Clones::total)).sum(), 0))
        }
    }

    /// Parte hecha de lo que tarda.
    fn progress(&self) -> f32 {
        let live = self.is_live && self.edit.is_none() && !self.is_shaping();
        match &self.sequence {
            Some(s) => s.progress(),
            None if live => self.live.passes() as f32 / MAX_PASSES as f32,
            None => 1.0,
        }
    }
}

impl Edit {
    /// Si trae valores del objeto elegido.
    fn values(&self) -> bool {
        self.object || self.modify || self.comb || self.flow || self.crowd || self.write || self.trace
    }
}

/// Cómo se llama una forma, cómo se hace, si se ve suave y a qué altura descansa en el suelo.
pub(super) type Shape = (&'static str, fn() -> Mesh, bool, f32);

/// Las que se pueden añadir, en el orden de los botones.
pub(super) const SHAPES: [Shape; 12] = [
    ("Cubo", || cube(1.0), false, 0.5),
    ("Esfera", || sphere(0.5, 64, 32), true, 0.5),
    ("Cilindro", || cylinder(0.5, 1.0, 64), false, 0.5),
    ("Cono", || cone(0.5, 1.0, 64), false, 0.5),
    ("Toro", || torus(0.5, 0.2, 96, 48), true, 0.2),
    ("Plano", || plane(4.0), false, 0.0),
    ("Cápsula", || capsule(0.3, 1.2, 48, 12), true, 0.6),
    ("Tubo hueco", || tube(0.5, 1.0, 64), false, 0.5),
    ("Muelle", || spring(0.4, 1.0, 5), true, 0.5),
    ("Engranaje", || gear(0.5, 0.2, 16), false, 0.1),
    ("Escalera", || stairs(1.5, 8), false, 0.75),
    ("Terreno", || terrain(8.0, 1.6, 128), true, 0.0),
];

/// Más copias, como objetos sueltos, harían lento todo lo demás.
const MOST_FREE: usize = 2000;

/// Quita la imagen de relieve, de rugosidad o de metal.
fn unmap(object: &mut Object, which: u32) {
    match which {
        0 => object.maps.relief = None,
        1 => object.maps.roughness = None,
        2 => object.maps.metallic = None,
        _ => {}
    }
}

/// Lo que hay que separar sus copias para que no se toquen.
fn span(object: &Object) -> f32 {
    let (low, high) = object.base().bounds().unwrap_or_default();
    let size = high - low;
    (size.x.max(size.y).max(size.z) * 1.25).max(0.01)
}

/// Giro e inclinación desde los que se mira de frente a un eje.
pub(super) type Standpoint = (f32, f32);

/// De frente, detrás, derecha, izquierda, arriba y abajo.
pub(super) const STANDPOINTS: [Standpoint; 6] =
    [(0.0, 0.0), (PI, 0.0), (FRAC_PI_2, 0.0), (-FRAC_PI_2, 0.0), (0.0, FRAC_PI_2), (0.0, -FRAC_PI_2)];

/// En el orden de los menús.
const SOLIDS: [Solid; 3] = [Solid::Join, Solid::Subtract, Solid::Intersect];

/// En el orden de los botones.
const UNWRAPS: [Unwrap; 4] = [Unwrap::Box, Unwrap::Pieces, Unwrap::Cylinder, Unwrap::Sphere];
