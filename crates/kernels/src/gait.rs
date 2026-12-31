//! Entrada segura a la forma de andar de un cuerpo (`native/gait.zig`).

type Point = [f32; 3];

/// Una parte del cuerpo: un objeto que cuelga de él, o un hueso. En metros desde los pies.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Part {
    pub low: Point,
    pub high: Point,
    /// De dónde a dónde va, si es un hueso.
    pub head: Point,
    pub tail: Point,
    /// En la lista, siempre antes que él; `u32::MAX` si no tiene.
    pub parent: u32,
    pub is_bone: bool,
    /// Lo que dice su nombre: 1, pierna; 2, brazo; 0, nada.
    pub hint: u32,
}

/// Cómo se mueve una parte.
#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct Limb {
    /// 0 si no se mueve sola.
    pub kind: u32,
    turn: f32,
    drop: f32,
    /// Alrededor de qué punto gira.
    pub pivot: Point,
}

/// Lo que ha pasado en un instante.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Step {
    pub seconds: f32,
    /// Metros por segundo sobre lo que pisa, y lo que miden sus piernas y él.
    pub speed: f32,
    pub leg: f32,
    pub height: f32,
    pub grounded: bool,
    pub wet: f32,
}

#[derive(Clone, Copy, Debug, Default)]
#[repr(C)]
pub struct Gait {
    phase: f32,
    /// Cuánto anda, de 0 a 1.
    pub stride: f32,
    air: f32,
    swim: f32,
    wide: f32,
    time: f32,
}

unsafe extern "C" {
    fn edilpir_gait_learn(parts: *const Part, count: usize, height: f32, limbs: *mut Limb) -> f32;
    fn edilpir_gait_step(gait: *mut Gait, step: *const Step);
    fn edilpir_gait_limb(gait: *const Gait, limb: *const Limb, out: *mut [f32; 2]);
    fn edilpir_gait_body(gait: *const Gait, height: f32, legs: bool, out: *mut Point);
}

/// Reconoce las piernas y los brazos de un cuerpo que mira hacia +Z. Devuelve cómo se mueve
/// cada parte y lo que miden las piernas, o cero.
pub fn learn(parts: &[Part], height: f32) -> (Vec<Limb>, f32) {
    let mut limbs = vec![Limb::default(); parts.len()];
    // SAFETY: las dos listas miden lo mismo, y un padre que no va antes no se mira.
    let leg = unsafe { edilpir_gait_learn(parts.as_ptr(), parts.len(), height, limbs.as_mut_ptr()) };
    (limbs, leg)
}

impl Gait {
    pub fn step(&mut self, step: &Step) {
        // SAFETY: son las mismas estructuras en los dos lados.
        unsafe { edilpir_gait_step(self, step) }
    }

    /// Lo que gira una parte alrededor de X y de Z.
    pub fn limb(&self, limb: &Limb) -> [f32; 2] {
        let mut out = [0.0; 2];
        // SAFETY: véase `step`.
        unsafe { edilpir_gait_limb(self, limb, &mut out) };
        out
    }

    /// Lo que sube el cuerpo, y lo que se inclina hacia delante y de lado.
    pub fn body(&self, height: f32, legs: bool) -> Point {
        let mut out = [0.0; 3];
        // SAFETY: véase `step`.
        unsafe { edilpir_gait_body(self, height, legs, &mut out) };
        out
    }
}
