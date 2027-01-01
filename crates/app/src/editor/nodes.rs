//! Los nodos del material del objeto elegido, los de la composición o los de lo que hace un
//! objeto al jugar.
//!
//! El panel es del núcleo (`crates/kernels/native/graph.zig`): trabaja sobre una copia
//! de los nodos, y aquí se ponen en su sitio.

use super::Editor;
use super::panels::Text;
use edilpir_kernels::compose::{CLIP, wants};
use edilpir_kernels::shader::{MOST, Node};
use edilpir_platform::Font;
use edilpir_scene::{Moves, ObjectId};
use edilpir_ui::{Rect, Ui};
use std::ffi::c_void;

/// Estado del panel. Lo cambia el núcleo.
#[repr(C)]
struct State {
    pan: [f32; 2],
    wheel: [f32; 2],
    what: u32,
    which: u32,
    seen: u32,
    /// Qué lista se ve: la del material, la de la composición o la de lo que hace al jugar.
    list: u32,
}

#[repr(C)]
struct Given {
    r: Rect,
    gap: i32,
    /// Objeto elegido, o `u32::MAX`.
    object: u32,
    name: Text,
    frame: u32,
    /// Objeto elegido, aunque se vea la composición, o `u32::MAX`.
    chosen: u32,
    /// Cuántas cosas hay en el montaje.
    clips: u32,
    /// Por nodo, cómo se llama lo que muestra de fuera, si lo hay.
    shows: [Text; MOST],
}

/// Lo que cambia el núcleo, además de los nodos.
#[repr(C)]
struct Extra {
    /// Las claves de cada nodo. Los materiales no tienen.
    moves: Moves,
    /// Fotograma al que ir, o `u32::MAX`.
    go: u32,
}

unsafe extern "C" {
    fn edilpir_graph_height(text: i32, gap: i32) -> i32;
    fn edilpir_graph(ui: *mut c_void, state: *mut State, given: *const Given, extra: *mut Extra, nodes: *mut [Node; MOST], count: usize) -> u32;
}

pub(super) struct Graph {
    pub open: bool,
    rect: Rect,
    state: State,
}

impl Default for Graph {
    fn default() -> Self {
        let state = State { pan: [0.0; 2], wheel: [0.0; 2], what: 0, which: 0, seen: u32::MAX, list: 0 };
        Graph { open: false, rect: Rect::default(), state }
    }
}

impl Graph {
    pub fn contains(&self, at: (i32, i32)) -> bool {
        self.open && self.rect.contains(at)
    }

    /// Qué lista se ve, desde 1, o 0 si está cerrado.
    pub fn shown(&self) -> u8 {
        if self.open { self.state.list as u8 + 1 } else { 0 }
    }

    pub fn wheel(&mut self, steps: f32, sideways: bool) {
        self.state.wheel[!sideways as usize] += steps;
    }
}

pub(super) fn height(font: &Font, gap: i32) -> i32 {
    // SAFETY: solo hace cuentas.
    unsafe { edilpir_graph_height(font.height as i32, gap) }
}

impl Editor {
    /// Abre los nodos del material (0), los de la composición (1) o los de al jugar (2). Si ya se ven, los cierra.
    pub(super) fn toggle_nodes(&mut self, list: u32) {
        self.graph.open = self.graph.shown() != list as u8 + 1;
        if self.graph.state.list != list {
            self.graph.state = State { list, ..Graph::default().state };
        }
        if self.graph.open {
            // Comparten el sitio.
            self.strip.open = false;
            self.close_code();
            self.strip.stop();
        }
    }

    pub(super) fn draw_nodes(&mut self, ui: &mut Ui, r: Rect, gap: i32) {
        self.graph.rect = r;
        let (composing, playing) = (self.graph.state.list == 1, self.graph.state.list == 2);
        let object = self.document.selection().and_then(|id| self.document.scene.get(id));
        let empty = Node { op: 0, mode: 0, links: [u32::MAX; 6], values: [0.0; 12], at: [0.0; 2] };
        let mut nodes = [empty; MOST];
        let (scene, frame) = (&self.document.scene, self.now());
        let steps = scene.timeline.steps_at(frame as f32);
        let own = if composing { &steps[..] } else { object.map_or(&[][..], |o| if playing { o.acts() } else { o.nodes() }) };
        nodes[..own.len()].copy_from_slice(own);
        let mut shows = [Text::NONE; MOST];
        for (name, node) in shows.iter_mut().zip(own).filter(|_| composing) {
            *name = match wants(node) {
                Some((CLIP, _, n)) => scene.timeline.clips.get(n as usize - 1).filter(|c| !c.is_empty()).map_or(Text::NONE, |c| c.name().into()),
                Some((_, _, n)) => scene.get(ObjectId(n - 1)).map_or(Text::NONE, |o| (&*o.name).into()),
                None => Text::NONE,
            };
        }
        let moves = if composing { scene.timeline.moves().clone() } else { std::array::from_fn(|_| Default::default()) };
        let mut extra = Extra { moves, go: u32::MAX };
        let given = Given {
            r,
            gap,
            object: if composing { 0 } else { object.map_or(u32::MAX, |o| o.id.0) },
            name: object.map_or(Text::NONE, |o| Text::from(&*o.name)),
            frame,
            chosen: object.map_or(u32::MAX, |o| o.id.0),
            clips: scene.timeline.clips.iter().filter(|c| !c.is_empty()).count() as u32,
            shows,
        };
        let (state, count) = (&mut self.graph.state, own.len());
        let mut left = u32::MAX;
        // SAFETY: las estructuras son las mismas en los dos lados, y el núcleo no pone más
        // de `MOST` nodos. Los nombres siguen en la escena, que nadie cambia mientras tanto, y
        // las claves cambian como en `Track`.
        ui.native(|ui| left = unsafe { edilpir_graph(ui, state, &given, &mut extra, &mut nodes, count) });
        let id = object.map(|o| o.id);
        let Some(new) = nodes.get(..left as usize) else {
            if extra.go != u32::MAX {
                self.go_to(extra.go);
            }
            return;
        };
        self.begin_change();
        let scene = &mut self.document.scene;
        let done = if composing { Some(scene.timeline.compose(new, extra.moves)) } else { id.and_then(|id| scene.get_mut(id)).map(|o| if playing { o.set_acts(new) } else { o.set_nodes(new) }) };
        if let Some(Err(error)) = done {
            self.message = error;
        }
    }
}
