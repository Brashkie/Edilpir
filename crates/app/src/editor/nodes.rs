//! Los nodos del material del objeto elegido.
//!
//! El panel es del núcleo (`crates/kernels/native/graph.zig`): trabaja sobre una copia
//! de los nodos, y aquí se ponen en el objeto.

use super::Editor;
use super::panels::Text;
use edilpir_kernels::shader::{MOST, Node};
use edilpir_platform::Font;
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
}

#[repr(C)]
struct Given {
    r: Rect,
    gap: i32,
    /// Objeto elegido, o `u32::MAX`.
    object: u32,
    name: Text,
}

unsafe extern "C" {
    fn edilpir_graph_height(text: i32, gap: i32) -> i32;
    fn edilpir_graph(ui: *mut c_void, state: *mut State, given: *const Given, nodes: *mut [Node; MOST], count: usize) -> u32;
}

pub(super) struct Graph {
    pub open: bool,
    rect: Rect,
    state: State,
}

impl Default for Graph {
    fn default() -> Self {
        let state = State { pan: [0.0; 2], wheel: [0.0; 2], what: 0, which: 0, seen: u32::MAX };
        Graph { open: false, rect: Rect::default(), state }
    }
}

impl Graph {
    pub fn contains(&self, at: (i32, i32)) -> bool {
        self.open && self.rect.contains(at)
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
    pub(super) fn toggle_nodes(&mut self) {
        self.graph.open = !self.graph.open;
        if self.graph.open {
            // Comparten el sitio.
            self.strip.open = false;
            self.strip.stop();
        }
    }

    pub(super) fn draw_nodes(&mut self, ui: &mut Ui, r: Rect, gap: i32) {
        self.graph.rect = r;
        let object = self.document.selection().and_then(|id| self.document.scene.get(id));
        let empty = Node { op: 0, mode: 0, links: [u32::MAX; 6], values: [0.0; 12], at: [0.0; 2] };
        let mut nodes = [empty; MOST];
        let own = object.map_or(&[][..], |o| o.nodes());
        nodes[..own.len()].copy_from_slice(own);
        let given = Given {
            r,
            gap,
            object: object.map_or(u32::MAX, |o| o.id.0),
            name: object.map_or(Text::NONE, |o| Text::from(&*o.name)),
        };
        let (state, count) = (&mut self.graph.state, own.len());
        let mut left = u32::MAX;
        // SAFETY: las estructuras son las mismas en los dos lados, y el núcleo no pone más
        // de `MOST` nodos.
        ui.native(|ui| left = unsafe { edilpir_graph(ui, state, &given, &mut nodes, count) });
        let Some(new) = nodes.get(..left as usize) else { return };
        let Some(id) = object.map(|o| o.id) else { return };
        self.begin_change();
        if let Some(Err(error)) = self.document.scene.get_mut(id).map(|o| o.set_nodes(new)) {
            self.message = error;
        }
    }
}
