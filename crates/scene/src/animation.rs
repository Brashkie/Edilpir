//! Fotogramas clave. Los guarda e interpola el núcleo en Zig
//! (`crates/kernels/native/track.zig`).

use crate::montage::{self, Clip};
use crate::sound::{MOST, Sound};
use crate::store::{self, Keys, Nodes};
use crate::{Lens, Material, Object, ObjectId, Scene, Shared, Transform, World};
use edilpir_kernels::compose;
use edilpir_kernels::shader::Node;
use edilpir_math::vec3;
use std::fmt;

pub use crate::store::Track;

/// Más de una hora a 24 fotogramas por segundo.
pub const MAX_FRAME: u32 = 100_000;

/// Cómo se pasa de una clave a la siguiente.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u32)]
pub enum Ease {
    /// Arranca y frena con suavidad.
    #[default]
    Smooth,
    Linear,
    /// Espera y salta.
    Hold,
}

const EASES: [Ease; 3] = [Ease::Smooth, Ease::Linear, Ease::Hold];

/// Lado de una clave.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Side {
    /// Por donde se llega a ella.
    In,
    /// Por donde se sale.
    Out,
}

/// Las claves de los nodos de la composición, en su mismo orden.
pub type Moves = [Track<12>; edilpir_kernels::shader::MOST];

/// Posición, rotación y escala.
pub type Motion = Track<9>;

/// Lo que se anima de un material o del mundo.
pub type Tints = Track<13>;

impl<const N: usize> PartialEq for Track<N> {
    fn eq(&self, o: &Self) -> bool {
        // SAFETY: son dos pistas vivas.
        unsafe { store::edilpir_track_equal(&self.0, &o.0) }
    }
}

impl<const N: usize> fmt::Debug for Track<N> {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.debug_list().entries(self.keys()).finish()
    }
}

impl<const N: usize> Track<N> {
    pub fn is_empty(&self) -> bool {
        self.0.is_null()
    }

    /// Fotogramas, valores, pasos, pendientes y cuáles se han fijado a mano.
    #[allow(clippy::type_complexity)]
    fn lists(&self) -> (&[f32], &[[f32; N]], &[u32], &[[[f32; N]; 2]], &[u32]) {
        if self.is_empty() {
            return Default::default();
        }
        let mut k = std::mem::MaybeUninit::<Keys>::uninit();
        // SAFETY: una pista que no es nula rellena `k` con sus listas, que tienen
        // `count` claves de `N` valores y no cambian mientras se preste `self`.
        unsafe {
            store::edilpir_track_view(&self.0, k.as_mut_ptr());
            let k = k.assume_init();
            use std::slice::from_raw_parts as list;
            let n = k.count;
            (list(k.frames, n), list(k.values.cast(), n), list(k.eases, n), list(k.slopes.cast(), n), list(k.fixed, n))
        }
    }

    pub fn frames(&self) -> impl Iterator<Item = u32> {
        self.lists().0.iter().map(|&f| f as u32)
    }

    pub fn keys(&self) -> impl Iterator<Item = (u32, [f32; N], Ease)> {
        let (frames, values, eases, ..) = self.lists();
        let ease = |e: u32| EASES.get(e as usize).copied().unwrap_or_default();
        frames.iter().zip(values).zip(eases).map(move |((f, v), e)| (*f as u32, *v, ease(*e)))
    }

    pub fn has(&self, frame: u32) -> bool {
        // SAFETY: la pista está viva, como en lo que sigue.
        unsafe { store::edilpir_track_find(&self.0, frame) != usize::MAX }
    }

    /// Pone una clave o cambia la que hay. Una nueva sigue el paso de la anterior.
    pub fn set(&mut self, frame: u32, value: [f32; N]) {
        // SAFETY: `value` tiene los `N` valores que se indican.
        unsafe { store::edilpir_track_set(&mut self.0, frame, value.as_ptr(), N) };
    }

    pub fn set_ease(&mut self, frame: u32, ease: Ease) {
        // SAFETY: véase `has`.
        unsafe { store::edilpir_track_set_ease(&mut self.0, frame, ease as u32) };
    }

    /// Paso que se sigue en un instante: el de la última clave que lo precede.
    pub fn ease_at(&self, frame: u32) -> Option<(u32, Ease)> {
        // SAFETY: véase `has`.
        let at = unsafe { store::edilpir_track_before(&self.0, frame) };
        let (frames, _, eases, ..) = self.lists();
        Some((*frames.get(at)? as u32, EASES.get(eases[at] as usize).copied().unwrap_or_default()))
    }

    pub fn remove(&mut self, frame: u32) -> bool {
        // SAFETY: véase `has`.
        unsafe { store::edilpir_track_remove(&mut self.0, frame) }
    }

    /// Cambia una clave de sitio. Si el destino está ocupado no hace nada.
    pub fn shift(&mut self, from: u32, to: u32) -> bool {
        // SAFETY: véase `has`.
        unsafe { store::edilpir_track_shift(&mut self.0, from, to) }
    }

    /// Mueve todas las claves. Las que se saldrían por delante se juntan en una.
    pub fn slide(&mut self, by: i32) {
        // SAFETY: véase `has`.
        unsafe { store::edilpir_track_slide(&mut self.0, by) };
    }

    /// Multiplica un valor en todas las claves.
    pub fn grow(&mut self, value: usize, by: f32) {
        assert!(value < N);
        // SAFETY: véase `has`, y el valor existe.
        unsafe { store::edilpir_track_grow(&mut self.0, value, by) };
    }

    /// Valores en un instante, o `None` si no hay claves.
    pub fn at(&self, frame: f32) -> Option<[f32; N]> {
        let mut out = [0.0; N];
        // SAFETY: `out` tiene los `N` valores que se indican.
        unsafe { store::edilpir_track_at(&self.0, frame, out.as_mut_ptr(), N) }.then_some(out)
    }

    /// Pendientes fijadas a mano: fotograma, valor, lado y unidades por fotograma.
    pub fn slopes(&self) -> impl Iterator<Item = (u32, usize, Side, f32)> {
        let (frames, _, _, slopes, fixed) = self.lists();
        frames.iter().enumerate().filter(|(i, _)| fixed[*i] != 0).flat_map(move |(i, &frame)| {
            let all = (0..N).flat_map(|k| [(k, Side::In), (k, Side::Out)]);
            all.filter(move |&(k, side)| fixed[i] & bit(k, side) != 0)
                .map(move |(k, side)| (frame as u32, k, side, slopes[i][side as usize][k]))
        })
    }
}

fn bit(value: usize, side: Side) -> u32 {
    1 << (value + side as usize * 16)
}

/// Una pista vista como curvas, tenga los valores que tenga por clave. `value` es
/// cuál de ellos.
pub trait Curves {
    /// Todos los valores en un instante; sobran los últimos.
    fn sample(&self, frame: f32) -> [f32; 16];
    /// Pendiente en unidades por fotograma. Con `None` vuelve a ser automática.
    fn set_slope(&mut self, frame: u32, value: usize, side: Side, slope: Option<f32>);
    /// Cambia un valor de una clave que ya existe.
    fn set_value(&mut self, frame: u32, value: usize, to: f32);
}

impl<const N: usize> Curves for Track<N> {
    fn sample(&self, frame: f32) -> [f32; 16] {
        let values = self.at(frame).unwrap_or([0.0; N]);
        std::array::from_fn(|i| values.get(i).copied().unwrap_or(0.0))
    }

    fn set_slope(&mut self, frame: u32, value: usize, side: Side, slope: Option<f32>) {
        let slope = slope.unwrap_or(f32::NAN);
        // SAFETY: el núcleo comprueba la clave y el valor.
        unsafe { store::edilpir_track_set_slope(&mut self.0, frame, value, side as usize, slope) };
    }

    fn set_value(&mut self, frame: u32, value: usize, to: f32) {
        // SAFETY: como en `set_slope`.
        unsafe { store::edilpir_track_set_value(&mut self.0, frame, value, to) };
    }
}

impl Transform {
    pub fn to_values(&self) -> [f32; 9] {
        let [p, r, s] = [self.position, self.rotation, self.scale];
        [p.x, p.y, p.z, r.x, r.y, r.z, s.x, s.y, s.z]
    }

    pub fn from_values(v: [f32; 9]) -> Transform {
        Transform {
            position: vec3(v[0], v[1], v[2]),
            rotation: vec3(v[3], v[4], v[5]),
            scale: vec3(v[6], v[7], v[8]),
        }
    }
}

/// Duración de la escena y claves de la cámara.
#[derive(Clone, Debug, PartialEq)]
#[repr(C)]
pub struct Timeline {
    /// Último fotograma; el primero es el 0.
    pub end: u32,
    pub fps: u32,
    /// Punto al que mira, distancia, giro e inclinación.
    pub camera: Track<6>,
    /// Sol, cielo, objetivo y acabado.
    pub weather: Tints,
    /// Los huecos libres están vacíos.
    pub sounds: [Sound; MOST],
    pub clips: [Clip; montage::MOST],
    pub(crate) steps: Nodes,
    /// Las claves de los valores de cada uno.
    pub(crate) moves: Moves,
}

pub(crate) fn no_moves() -> Moves {
    std::array::from_fn(|_| Track::default())
}

impl Default for Timeline {
    fn default() -> Self {
        Timeline { end: 100, fps: 24, camera: Track::default(), weather: Tints::default(), sounds: Default::default(), clips: Default::default(), steps: Nodes::default(), moves: no_moves() }
    }
}

impl Timeline {
    /// La composición: los nodos que cambian la imagen entera antes del acabado.
    pub fn steps(&self) -> &[Node] {
        &self.steps
    }

    /// Las claves de sus valores.
    pub fn moves(&self) -> &Moves {
        &self.moves
    }

    /// La composición con los valores que tiene en un instante.
    pub fn steps_at(&self, frame: f32) -> Vec<Node> {
        let mut nodes = self.steps.to_vec();
        for (node, track) in nodes.iter_mut().zip(&self.moves) {
            node.values = track.at(frame).unwrap_or(node.values);
        }
        nodes
    }

    /// Si algo de la composición cambia con el tiempo.
    pub fn has_moves(&self) -> bool {
        self.moves.iter().any(|t| !t.is_empty())
    }

    /// Cambia la composición, sin claves. Si no se puede hacer, no cambia nada.
    pub fn set_steps(&mut self, nodes: &[Node]) -> Result<(), String> {
        self.compose(nodes, no_moves())
    }

    /// Como `set_steps`, con las claves de cada nodo.
    pub fn compose(&mut self, nodes: &[Node], moves: Moves) -> Result<(), String> {
        if !compose::check(nodes) {
            return Err("Los nodos de la composición no son válidos".into());
        }
        self.steps = nodes.into();
        self.moves = moves;
        self.moves[nodes.len()..].fill(Track::default());
        Ok(())
    }
}

impl Material {
    /// Lo que se puede animar. El núcleo usa el mismo orden al colocar la escena.
    pub fn to_values(&self) -> [f32; 13] {
        let ([r, g, b], [x, y, z]) = (self.color, self.second);
        [r, g, b, self.metallic, self.roughness, self.emission, self.glass, self.ior, x, y, z, self.pattern_scale, self.relief]
    }
}

impl World {
    /// Como `Material::to_values`.
    pub fn to_values(&self) -> [f32; 13] {
        let mut values = [0.0; 13];
        values[..5].copy_from_slice(&[self.sun_azimuth, self.sun_elevation, self.sun_strength, self.sky_strength, self.haze]);
        let l: &Lens = &self.lens;
        values[5..].copy_from_slice(&l.to_array());
        values
    }
}

impl Object {
    /// Pone una clave con el material actual.
    pub fn key_material(&mut self, frame: u32) {
        self.tints.set(frame, self.material.to_values());
    }

    /// Cambia el material. Si está animado, en una clave.
    pub fn paint(&mut self, material: Material, frame: u32) {
        self.material = material;
        if !self.tints.is_empty() {
            self.key_material(frame);
        }
    }

    /// Cambia la posición, el giro y la escala. Si está animado, en una clave.
    pub fn place(&mut self, transform: Transform, frame: u32) {
        self.transform = transform;
        if !self.motion.is_empty() {
            self.set_key(frame);
        }
    }
}

impl Scene {
    /// Pone una clave con el sol, el cielo, el objetivo y el acabado actuales.
    pub fn key_world(&mut self, frame: u32) {
        self.timeline.weather.set(frame, self.world.to_values());
    }

    /// Cambia el mundo. Si está animado, en una clave.
    pub fn set_world(&mut self, world: World, frame: u32) {
        self.world = world;
        if !self.timeline.weather.is_empty() {
            self.key_world(frame);
        }
    }

    pub fn is_animated(&self) -> bool {
        !self.timeline.camera.is_empty() || !self.timeline.weather.is_empty() || self.objects.iter().any(|o| o.is_animated())
    }

    /// Cambia el número de lo que los nodos usan del montaje, cuando cambia de sitio.
    pub(crate) fn renumber_clips(&mut self, new: impl Fn(u32) -> u32) {
        let mut nodes = self.timeline.steps.to_vec();
        let mut changed = false;
        for node in &mut nodes {
            if let Some((compose::CLIP, _, which)) = compose::wants(node) {
                node.values[0] = new(which) as f32;
                changed |= node.values[0] != which as f32;
            }
        }
        if changed {
            self.timeline.steps = nodes[..].into();
        }
    }

    /// Coloca los objetos con claves donde les toca en un instante.
    pub fn pose(&mut self, frame: f32) {
        self.place(frame);
        self.refresh(None);
    }

    /// Muestra cada objeto en su postura, salvo el que se indique, en reposo.
    pub(crate) fn refresh(&mut self, rest: Option<ObjectId>) {
        let mut from = 0;
        while let Some(at) = self.next_stale(from, rest) {
            let object = Shared::make_mut(&mut self.objects[at]);
            object.refresh(rest == Some(object.id));
            from = at + 1;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_stay_in_order_and_can_be_moved() {
        let mut t = Track::<1>::default();
        assert_eq!(t.at(3.0), None);
        [(20, 2.0), (0, 0.0), (10, 1.0), (10, 5.0)].iter().for_each(|&(f, v)| t.set(f, [v]));
        t.set_ease(10, Ease::Hold);
        assert_eq!(t.frames().collect::<Vec<_>>(), [0, 10, 20]);
        assert_eq!((t.at(10.0), t.at(19.0)), (Some([5.0]), Some([5.0])));
        assert_eq!(t.ease_at(15), Some((10, Ease::Hold)));
        assert!(!t.shift(10, 20) && t.shift(10, 30) && !t.has(10));
        assert_eq!(t.ease_at(40), Some((30, Ease::Hold)));
        assert!(t.remove(30) && !t.remove(30) && t.at(99.0) == Some([2.0]));
    }

    #[test]
    fn materials_and_the_world_are_animated_saved_and_shifted() {
        let mut scene = Scene::default();
        let o = scene.add("Bola", std::sync::Arc::new(edilpir_geometry::cube(1.0)), false);
        let id = o.id;
        o.key_material(0);
        let hot = Material { color: [1.0, 0.2, 0.0], emission: 10.0, relief: -1.0, ..o.material };
        o.paint(hot, 20);
        scene.key_world(0);
        let mut night = scene.world;
        (night.sun_elevation, night.lens.vignette) = (0.0, 0.8);
        scene.set_world(night, 20);
        let look = |s: &Scene, f: f32| {
            let mut s = s.clone();
            s.pose(f);
            (s.get(id).unwrap().material, s.world)
        };
        assert_eq!(look(&scene, 20.0), (hot, night));
        let (cool, day) = look(&scene, 0.0);
        assert_eq!((cool.emission, cool.relief, day.lens.vignette), (0.0, Material::default().relief, 0.0));
        let (warm, dusk) = look(&scene, 10.0);
        assert!((warm.emission - 5.0).abs() < 1e-4 && (dusk.lens.vignette - 0.4).abs() < 1e-5);
        assert!(scene.is_animated() && scene.objects[0].has_key(20));
        let path = std::env::temp_dir().join(format!("edilpir-tintes-{}.edil", std::process::id()));
        crate::save(&scene, &path).unwrap();
        let back = crate::load(&path);
        std::fs::remove_file(&path).unwrap();
        let back = back.unwrap();
        assert_eq!((&back.timeline, &back.objects[0].tints), (&scene.timeline, &scene.objects[0].tints));
        assert_eq!(look(&back, 7.0), look(&scene, 7.0));
        let o = scene.get_mut(id).unwrap();
        o.shift_key(20, 30);
        assert!(!o.has_key(20) && o.remove_key(30) && o.remove_key(0) && !o.is_animated());
    }

    #[test]
    fn the_composition_is_animated_saved_and_follows_its_clips() {
        use crate::Clip;
        let mut scene = Scene::default();
        for name in ["Uno", "Dos", "Tres"] {
            scene.add_clip(Clip::title(name, 0, 9)).unwrap();
        }
        const NONE: u32 = u32::MAX;
        let node = |op, from: u32, value| {
            let mut n = Node { op, mode: 0, links: [NONE; 6], values: [0.0; 12], at: [0.0; 2] };
            (n.links[0], n.values[0]) = (from, value);
            n
        };
        let nodes = [node(compose::CLIP, NONE, 2.0), node(5, 0, 0.0), node(0, 1, 1.0)];
        let mut moves = no_moves();
        moves[1].set(0, [0.0; 12]);
        moves[1].set(10, [4.0; 12]);
        moves[1].set_ease(0, Ease::Linear);
        moves[7].set(0, [1.0; 12]); // de nadie
        scene.timeline.compose(&nodes, moves).unwrap();
        assert!(scene.timeline.has_moves() && scene.timeline.moves()[7].is_empty());
        let at = |s: &Scene, f| s.timeline.steps_at(f).iter().map(|n| n.values[0]).collect::<Vec<_>>();
        assert_eq!((at(&scene, 5.0), at(&scene, 99.0)), (vec![2.0, 2.0, 1.0], vec![2.0, 4.0, 1.0]));
        let path = std::env::temp_dir().join(format!("edilpir-nodos-{}.edil", std::process::id()));
        crate::save(&scene, &path).unwrap();
        let back = crate::load(&path);
        std::fs::remove_file(&path).unwrap();
        assert_eq!(back.unwrap().timeline, scene.timeline);
        // «Dos» sigue siendo «Dos», esté donde esté.
        let shown = |s: &Scene| (s.timeline.steps()[0].values[0] as usize).checked_sub(1).map(|i| s.timeline.clips[i].name().to_owned());
        for (what, name) in [(0, "Dos"), (1, "Dos"), (2, "Dos")] {
            match what {
                0 => _ = scene.raise_clip(0),
                1 => _ = scene.raise_clip(0),
                _ => _ = scene.split_clip(0, 4).unwrap(),
            }
            assert_eq!(shown(&scene).as_deref(), Some(name), "{what}");
        }
        scene.remove_clip(0);
        assert_eq!(shown(&scene).as_deref(), Some("Dos"));
        let which = scene.timeline.steps()[0].values[0] as usize - 1;
        scene.remove_clip(which);
        assert_eq!(shown(&scene), None);
        scene.timeline.set_steps(&nodes).unwrap();
        assert!(!scene.timeline.has_moves());
    }

    #[test]
    fn slopes_travel_with_their_key() {
        let mut t = Track::<2>::default();
        [(0, 0.0), (10, 1.0), (20, 2.0)].iter().for_each(|&(f, v)| t.set(f, [v, v]));
        t.set_slope(10, 1, Side::Out, Some(-0.5));
        t.set_slope(10, 1, Side::In, Some(f32::NAN));
        assert!(t.at(11.0).unwrap()[1] < 1.0 && t.at(11.0).unwrap()[0] > 1.0);
        assert!(t.shift(10, 12) && !t.has(10));
        t.set(5, [0.0; 2]);
        assert_eq!(t.slopes().collect::<Vec<_>>(), [(12, 1, Side::Out, -0.5)]);
        t.set_value(12, 0, 9.0);
        t.set_value(13, 0, 9.0);
        assert_eq!((t.at(12.0), t.frames().count()), (Some([9.0, 1.0]), 4));
        t.set_slope(12, 1, Side::Out, None);
        assert_eq!(t.slopes().count(), 0);
    }
}
