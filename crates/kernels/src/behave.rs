//! Entrada segura a los nodos de lo que hace un objeto al jugar (`native/behave.zig`).

use crate::shader::{MOST, Node};

/// Las teclas del nodo «Tecla», en su orden. Los números son los de los scripts.
pub const KEYS: [u32; 15] = [32, 69, 70, 81, 84, 88, 49, 50, 51, 256, 258, 259, 260, 261, 262];

/// Lo que recuerda un objeto de una imagen a otra.
#[derive(Clone, Debug)]
#[repr(C)]
struct Mind {
    held: [[f32; 2]; MOST],
    was: u64,
    begun: u32,
}

/// Cómo está todo. Sitio, giro en radianes y escala.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct View {
    pub seconds: f32,
    pub time: f32,
    pub points: f32,
    pub start: [f32; 9],
    pub pose: [f32; 9],
    pub player: [f32; 3],
    /// Hacia dónde mira quien juega.
    pub facing: f32,
    /// Un bit por cada una de `KEYS`.
    pub keys: u32,
    pub touching: bool,
    /// Si nada tapa a quien juega. Solo cuenta si `Behavior::looks`.
    pub seen: bool,
    pub copied: bool,
    pub seed: u32,
}

/// Lo que hay que hacer. Cada número, en `native/behave.zig`.
#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct Wants {
    pub pose: [f32; 9],
    pub delta: [f32; 6],
    /// 0 no se mueve, 1 se mueve poco a poco, 2 va de golpe.
    pub moved: u32,
    /// 1 cambia de color, 2 vuelve al suyo.
    pub paint: u32,
    pub color: [f32; 3],
    pub glow: f32,
    /// 1 se ve, 2 se oculta, 3 desaparece del todo.
    pub show: u32,
    pub push: [f32; 3],
    /// Lo mismo, a quien juega.
    pub shove: [f32; 3],
    /// 1 aquí, 2 donde quien juega.
    pub copy: u32,
    pub points: f32,
    /// Qué mensaje y qué sonido, desde 1.
    pub say: u32,
    pub number: f32,
    pub sound: u32,
    pub beep: [f32; 2],
    /// 1 gana, 2 vuelve al principio.
    pub finish: u32,
}

unsafe extern "C" {
    fn edilpir_behave_check(nodes: *const Node, count: usize) -> bool;
    fn edilpir_behave_looks(nodes: *const Node, count: usize) -> bool;
    fn edilpir_behave_run(nodes: *const Node, count: usize, mind: *mut Mind, view: *const View, out: *mut Wants);
}

/// Si se pueden seguir: cada uno usa solo los anteriores.
pub fn check(nodes: &[Node]) -> bool {
    // SAFETY: solo lee la lista.
    unsafe { edilpir_behave_check(nodes.as_ptr(), nodes.len()) }
}

/// Los nodos de un objeto en una partida.
#[derive(Clone, Debug)]
pub struct Behavior {
    nodes: Box<[Node]>,
    mind: Mind,
    /// Si alguno quiere saber si ve a quien juega.
    pub looks: bool,
}

impl Behavior {
    /// Nada, si no hay nodos o no valen.
    pub fn new(nodes: &[Node]) -> Option<Behavior> {
        if nodes.is_empty() || !check(nodes) {
            return None;
        }
        // SAFETY: solo lee la lista, ya comprobada.
        let looks = unsafe { edilpir_behave_looks(nodes.as_ptr(), nodes.len()) };
        Some(Behavior { nodes: nodes.into(), mind: Mind { held: [[0.0; 2]; MOST], was: 0, begun: 0 }, looks })
    }

    /// El de una copia, que empieza de nuevo.
    pub fn fresh(&self) -> Behavior {
        Behavior { mind: Mind { held: [[0.0; 2]; MOST], was: 0, begun: 0 }, ..self.clone() }
    }

    /// Pasa una imagen.
    pub fn run(&mut self, view: &View) -> Wants {
        let mut out = Wants::default();
        // SAFETY: los nodos están comprobados y las estructuras son las mismas en los dos lados.
        unsafe { edilpir_behave_run(self.nodes.as_ptr(), self.nodes.len(), &mut self.mind, view, &mut out) };
        out
    }
}
