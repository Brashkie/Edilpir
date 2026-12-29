//! Los paneles que rodean a la vista.
//!
//! Son del núcleo (`crates/kernels/native/bars.zig` y `side.zig`): los dibuja y dice
//! qué se ha hecho en ellos. Aquí se le da lo que enseñan, y lo que se ha hecho se
//! aplica al documento.

use super::skeleton::{Joint, Task};
use super::{Axis, Editor, MAX_PASSES, Modal, Request, Slot, skeleton, uv};
use crate::orbit::native;
use edilpir_geometry::{Mesh, Modifiers, Solid, Unwrap, cone, cube, cylinder, plane, sphere, torus};
use edilpir_kernels::sculpt::Brush;
use edilpir_kernels::view::{MotionKind, Tool};
use edilpir_math::Vec3;
use edilpir_scene::{
    Document, Material, Object, ObjectId, Pattern, Physics, Scene, Shared, Transform, WeightMode, World,
};
use edilpir_platform::{Key, Pointer};
use edilpir_ui::{Rect, Ui, Words};
use std::f32::consts::{FRAC_PI_2, PI};
use std::ffi::c_void;
use std::ptr::null;

/// Que no hay ninguno.
const NONE: u32 = u32::MAX;

/// Lo que se ha pedido con un botón. El orden es el del núcleo.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
#[repr(u32)]
#[allow(dead_code)] // casi todos los crea el núcleo
enum Order {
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
}

#[derive(Clone, Copy, Default)]
#[repr(C)]
struct Act {
    order: Order,
    value: u32,
}

#[derive(Clone, Copy)]
#[repr(C)]
pub(super) struct Text {
    bytes: *const u8,
    len: usize,
}

impl Text {
    pub const NONE: Text = Text { bytes: null(), len: 0 };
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
    /// Objetos, edición, escultura o esqueleto.
    mode: u32,
    element: u32,
    tool: u32,
    task: u32,
    bone: u32,
    live: bool,
    denoise: bool,
    timeline: bool,
    nodes: bool,
    boxing: bool,
    flat: bool,
    split: bool,
    side: bool,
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
    Physics,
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
    closed: u32,
    last: u32,
    named: u32,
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

    modify: bool,
    modifiers: Modifiers,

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
    fn edilpir_menu_key(shell: *mut Shell, code: u32);
    fn edilpir_popups(ui: *mut c_void, given: *const Given, shell: *mut Shell, act: *mut Act);
    fn edilpir_gizmo_hit(look: *const Look) -> u32;
    fn edilpir_ball_hit(look: *const Look) -> u32;
    fn edilpir_view_overlay(ui: *mut c_void, look: *const Look, name: *const Text, what: *const Text);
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
                _ => 0,
            },
            element: self.edit.as_ref().map_or(0, |e| e.mode as u32),
            tool: self.modal.as_ref().map_or(NONE, |m| m.tool as u32),
            task: skeleton.map_or(0, |s| s.task as u32),
            bone: skeleton.and_then(|s| s.chosen).map_or(NONE, |j| j.bone() as u32),
            live: self.is_live,
            denoise: self.live.denoise,
            timeline: self.strip.open,
            nodes: self.graph.open,
            boxing: self.box_armed,
            flat: self.main_orbit().is_flat(),
            split: self.panes.is_split(),
            side: self.panes.is_side(),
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
    pub(super) fn popups(&mut self, ui: &mut Ui, gap: i32) -> Option<Request> {
        let (given, mut act) = (self.given(gap), Act::default());
        let shell = &mut self.shell;
        // SAFETY: véase la nota de este bloque.
        ui.native(|ui| unsafe { edilpir_popups(ui, &given, shell, &mut act) });
        self.obey(act)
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
        let (name, what) = (Text::from(name.as_str()), Text::from(what.as_str()));
        // SAFETY: véase la nota de este bloque; los textos viven hasta el final.
        ui.native(|ui| unsafe { edilpir_view_overlay(ui, &look, &name, &what) });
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
        };
        // Lo que sigue tiene que vivir hasta después de la llamada. La página puede
        // cambiar en ella, y entonces lo suyo se ve en el fotograma siguiente.
        let (mut wrong, mut levels, mut faces, mut lines) = (None, Vec::new(), Vec::new(), Vec::new());
        if let Some(o) = &object {
            let base = o.base();
            (known.vertices, known.triangles) = (base.positions().len(), base.triangles().len());
            known.shown = o.mesh.triangles().len();
            known.cutters = self.document.scene.cutters(o.id).len();
            known.maps = o.maps.all().map(|m| m.as_ref().map_or(Text::NONE, |t| t.name.as_str().into()));
            if self.side.tab == Tab::Physics {
                known.pinned = o.pinned().len();
                (known.simulation, known.ready, wrong) = self.simulation();
                known.wrong = wrong.as_deref().map_or(Text::NONE, Text::from);
            }
            if self.side.tab == Tab::Object
                && let Some(edit) = &self.edit
            {
                known.has_uvs = edit.mesh.has_uvs();
                faces = edit.faces();
                known.faces = faces.len();
                if faces.is_empty() {
                    faces = (0..edit.mesh.faces.len()).collect();
                }
                if known.has_uvs {
                    (known.low, known.high) = uv::bounds(&edit.mesh, &faces);
                    lines = uv::outlines(&edit.mesh, &faces);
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
        drop(wrong);
        // SAFETY: `None` es el nulo de todos los tipos que contiene, y el núcleo ha
        // escrito lo demás: sin objeto, los valores de ninguno, que no se leen.
        let edit = unsafe { edit.assume_init() };
        self.apply_side(&edit, object, &faces)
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
    fn apply_side(&mut self, edit: &Edit, object: Option<Shared>, faces: &[usize]) -> Option<Request> {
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
        );
        if let Some(mut own) = object
            && (edit.object || edit.modify || edit.turn || edit.place || changes || edit.act.order == Order::CreateUvs)
        {
            let id = own.id;
            let target = Shared::make_mut(&mut own);
            if (edit.object || edit.modify || changes) && self.change(target, edit) {
                let mut edited = self.document.scene.clone();
                if let Some(old) = edited.objects.iter_mut().find(|o| o.id == id) {
                    if old.transform != target.transform {
                        target.place(target.transform, self.now());
                    }
                    *old = own;
                }
                scene = Some(edited);
            } else if edit.turn {
                self.turn_bone(id, edit.turned);
            } else {
                if edit.place {
                    self.edit_uvs(|mesh| uv::place(mesh, faces, &edit.placing));
                }
                if edit.act.order == Order::CreateUvs {
                    self.create_uvs(id);
                }
            }
        }
        if edit.sky {
            scene.get_or_insert_with(|| self.document.scene.clone()).world = edit.world;
        }
        if let Some(scene) = scene {
            self.begin_change();
            self.document.scene = scene;
        }
        match edit.act.order {
            Order::Unwrap => self.edit_uvs(|mesh| mesh.unwrap(faces, UNWRAPS[edit.act.value as usize])),
            // Al llegar al panel se ha pasado por otras vistas.
            Order::UvsFromView => self.in_main(|e| e.project_uvs(faces)),
            Order::FitUvs => self.edit_uvs(|mesh| uv::fit(mesh, faces)),
            _ => return self.obey(edit.act),
        }
        None
    }

    /// Cambia un objeto como diga el panel. Devuelve si ha quedado distinto.
    fn change(&mut self, object: &mut Object, edit: &Edit) -> bool {
        let mut changed = edit.object;
        if edit.object {
            (object.transform, object.material) = (edit.transform, edit.material);
            (object.physics, object.smooth) = (edit.physics, edit.smooth);
            match edit.remove {
                0 => object.maps.relief = None,
                1 => object.maps.roughness = None,
                2 => object.maps.metallic = None,
                _ => {}
            }
        }
        if edit.modify {
            match object.set_modifiers(edit.modifiers) {
                Ok(()) => (object.smooth, changed) = (edit.smooth, true),
                Err(error) => self.message = error,
            }
        }
        match edit.act.order {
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
            _ => {}
        }
        changed
    }

    /// Los puntos por los que se quiere sujetar una tela.
    fn pins(&mut self, object: &Object, order: Order) -> Option<Vec<Vec3>> {
        match (order, &self.edit) {
            (Order::PinTop, _) => Some(super::physics::upper(object)),
            (Order::Unpin, _) => Some(Vec::new()),
            (_, Some(edit)) => {
                Some(edit.vertices().into_iter().map(|v| edit.mesh.positions[v as usize]).collect())
            }
            _ => {
                self.message = "Pulsa Tab, elige los vértices que la sujetan y vuelve a pulsar Selección".into();
                None
            }
        }
    }

    /// Pasa a objetos, edición, escultura o esqueleto.
    fn set_mode(&mut self, mode: u32) {
        let now = self.given(0).mode;
        match if mode == 0 { now } else { mode } {
            _ if mode == now => {}
            1 => self.toggle_edit(),
            2 => self.toggle_sculpt(),
            3 => self.toggle_skeleton(),
            _ => {}
        }
    }

    /// Hace lo que se ha pedido con un botón.
    fn obey(&mut self, act: Act) -> Option<Request> {
        match act.order {
            Order::New => return Some(Request::New),
            Order::Open => return Some(Request::Open),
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
            Order::Denoise => {
                self.live.denoise = !self.live.denoise;
                self.live.stale = true;
            }
            Order::Timeline => {
                self.strip.open = !self.strip.open;
                self.strip.stop();
                self.graph.open = false;
            }
            Order::Nodes => self.toggle_nodes(),
            Order::Box => self.box_armed = !self.box_armed,
            Order::Key => {
                self.edit_key(edilpir_ui::key(act.value));
            }
            Order::Tool => self.start_modal([Tool::Move, Tool::Rotate, Tool::Scale][act.value as usize]),
            Order::Shape => {
                type Shape = (&'static str, fn() -> Mesh, bool, f32);
                let shapes: [Shape; 6] = [
                    ("Cubo", || cube(1.0), false, 0.5),
                    ("Esfera", || sphere(0.5, 64, 32), true, 0.5),
                    ("Cilindro", || cylinder(0.5, 1.0, 64), false, 0.5),
                    ("Cono", || cone(0.5, 1.0, 64), false, 0.5),
                    ("Toro", || torus(0.5, 0.2, 96, 48), true, 0.2),
                    ("Plano", || plane(4.0), false, 0.0),
                ];
                let (name, mesh, smooth, height) = shapes[act.value as usize];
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
            (7, two(scene.objects.iter().map(|o| o.mesh.triangles().len()).sum(), 0))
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

/// Giro e inclinación desde los que se mira de frente a un eje.
pub(super) type Standpoint = (f32, f32);

/// De frente, detrás, derecha, izquierda, arriba y abajo.
pub(super) const STANDPOINTS: [Standpoint; 6] =
    [(0.0, 0.0), (PI, 0.0), (FRAC_PI_2, 0.0), (-FRAC_PI_2, 0.0), (0.0, FRAC_PI_2), (0.0, -FRAC_PI_2)];

/// En el orden de los menús.
const SOLIDS: [Solid; 3] = [Solid::Join, Solid::Subtract, Solid::Intersect];

/// En el orden de los botones.
const UNWRAPS: [Unwrap; 4] = [Unwrap::Box, Unwrap::Pieces, Unwrap::Cylinder, Unwrap::Sphere];
