//! Documento: objetos, mundo, historial y formato de proyecto.

mod animation;
mod clones;
mod curve;
mod document;
mod family;
mod role;
mod script;
pub use script::Tongue;
pub use role::{Role, RoleKind};
mod format;
mod hair;
#[cfg(test)]
mod jpeg;
mod letters;
mod link;
mod look;
mod physics;
mod rig;
mod shatter;
mod montage;
mod sound;
mod store;
mod swarm;
mod texture;

pub use animation::{Curves, Ease, MAX_FRAME, Motion, Moves, Side, Timeline, Tints, Track};
pub use document::Document;
pub use texture::{Texture, encode_png, stored_png};
pub use format::{from_bytes, load, save, to_bytes};
pub use hair::{Hair, Sight};
pub use swarm::{Swarm, SwarmShape};
pub use clones::Clones;
pub use curve::{Curve, CurveKind, Knot, Row, Stop, between, starting};
pub use letters::Letters;
pub use shatter::{BreakKind, Breaking, MOST_PIECES};
pub use edilpir_kernels::render::Lens;
pub use edilpir_kernels::shader::{Average, Node};
pub use link::{Link, Linked};
pub use montage::{Clip, ClipKind};
pub use sound::{MOST as MOST_SOUNDS, Sound};
pub use physics::{Bake, Physics, PhysicsKind, Simulation};
pub use rig::{MAX_BONES, Weight, WeightMode, WeightStroke, through};
pub use store::{Bone, Objects, Shared, Text};

use edilpir_geometry::{Mesh, Modifiers};
use edilpir_math::{Affine, Vec3, vec3};
use rig::{Painted, Skin};
use std::sync::Arc;
use store::{Bones, Copies, Guides, Knots, Lines, Nodes, Points, Strands, Swarms, Types};

/// Identificador estable: no se reutiliza ni cambia al reordenar.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
#[repr(transparent)]
pub struct ObjectId(pub u32);

#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Transform {
    pub position: Vec3,
    /// Ángulos de Euler en radianes (X, luego Y, luego Z).
    pub rotation: Vec3,
    pub scale: Vec3,
}

impl Default for Transform {
    fn default() -> Self {
        Transform { position: Vec3::ZERO, rotation: Vec3::ZERO, scale: Vec3::ONE }
    }
}

impl Transform {
    pub fn matrix(&self) -> Affine {
        let r = Affine::rotation(self.rotation);
        Affine {
            x: r.x * self.scale.x,
            y: r.y * self.scale.y,
            z: r.z * self.scale.z,
            t: self.position,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Material {
    /// Color lineal.
    pub color: [f32; 3],
    pub metallic: f32,
    pub roughness: f32,
    pub emission: f32,
    /// De 0, opaco, a 1, cristal que se atraviesa.
    pub glass: f32,
    /// Índice de refracción.
    pub ior: f32,
    pub pattern: Pattern,
    /// El otro color de los cuadros y del ruido.
    pub second: [f32; 3],
    /// Repeticiones por unidad.
    pub pattern_scale: f32,
    /// Coloca el dibujo y los mapas según las UV de la malla, si las tiene.
    pub mapped: bool,
    /// Cuánto se nota el mapa de relieve; negativo lo hunde.
    pub relief: f32,
}

/// Dibujo del color de un material, en el espacio del objeto.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u32)]
pub enum Pattern {
    #[default]
    Plain,
    Checker,
    Noise,
    /// La imagen de `Object::texture`; sin ella equivale a `Plain`.
    Image,
}

impl Default for Material {
    fn default() -> Self {
        Material {
            color: [0.7; 3],
            metallic: 0.0,
            roughness: 0.5,
            emission: 0.0,
            glass: 0.0,
            ior: 1.5,
            pattern: Pattern::Plain,
            second: [0.1; 3],
            pattern_scale: 1.0,
            mapped: false,
            relief: 1.0,
        }
    }
}

/// Imágenes que cambian algo distinto del color.
#[derive(Clone, Debug, Default)]
#[repr(C)]
pub struct Maps {
    /// Normales: hacia dónde se inclina la superficie en cada punto.
    pub relief: Option<Arc<Texture>>,
    /// Su canal verde multiplica la rugosidad.
    pub roughness: Option<Arc<Texture>>,
    /// Su canal azul multiplica el metal.
    pub metallic: Option<Arc<Texture>>,
}

impl Maps {
    pub fn all(&self) -> [&Option<Arc<Texture>>; 3] {
        [&self.relief, &self.roughness, &self.metallic]
    }

    pub fn is_empty(&self) -> bool {
        self.all().iter().all(|m| m.is_none())
    }
}

/// La malla se comparte: duplicar un objeto o guardar un paso de historial no
/// copia geometría. Es la estructura `Object` del núcleo.
#[derive(Debug)]
#[repr(C)]
pub struct Object {
    pub id: ObjectId,
    /// Normales interpoladas en el render.
    pub smooth: bool,
    /// Se muestra en reposo aunque tenga otra postura.
    resting: bool,
    /// Ni se ve ni sale en el render.
    pub hidden: bool,
    /// La que se ve, en su postura y con los modificadores ya aplicados. Para
    /// cambiarla, `set_base`.
    pub mesh: Arc<Mesh>,
    pub transform: Transform,
    pub material: Material,
    pub name: Text,
    /// La que se edita. Si no hay nada que aplicarle, la misma.
    base: Arc<Mesh>,
    pub texture: Option<Arc<Texture>>,
    pub maps: Maps,
    /// Reparto entre los huesos con el que se ha hecho `mesh` por última vez.
    skin: Option<Arc<Skin>>,
    /// El reparto hecho a mano, si lo hay.
    painted: Option<Arc<Painted>>,
    /// Claves de la animación. Si las hay, `transform` es la del fotograma actual.
    pub motion: Motion,
    bones: Bones,
    /// Huesos en la postura con la que se ha hecho `mesh`; ninguno en reposo.
    shown: Bones,
    modifiers: Modifiers,
    pub physics: Physics,
    pins: Points,
    /// Los del material.
    nodes: Nodes,
    /// Los de lo que hace al jugar.
    acts: Nodes,
    /// Cómo es su pelo, si lo tiene, y los puntos entre los que crece.
    hair: Strands,
    scalp: Points,
    /// Lo peinado a mano.
    combed: Guides,
    /// Cómo son las partículas que echa, si las echa.
    swarm: Swarms,
    /// Cómo se repite, si se repite.
    clones: Copies,
    /// Cómo son las letras, si es un texto.
    letters: Types,
    /// Qué sale de su línea y por dónde pasa, si es una curva.
    curve: Lines,
    knots: Knots,
    /// Claves del material.
    pub tints: Tints,
    link: Link,
    family: family::Family,
    /// Lo que hace cuando se juega.
    pub role: Role,
    script: Text,
}

impl Object {
    /// Sin número ni nombre, que se los da la escena.
    pub(crate) fn new(mesh: Arc<Mesh>, smooth: bool) -> Object {
        Object {
            id: ObjectId(0),
            name: Text::from(""),
            base: mesh.clone(),
            mesh,
            texture: None,
            maps: Maps::default(),
            skin: None,
            painted: None,
            motion: Motion::default(),
            bones: Bones::default(),
            shown: Bones::default(),
            transform: Transform::default(),
            material: Material::default(),
            modifiers: Modifiers::default(),
            physics: Physics::default(),
            pins: Points::default(),
            nodes: Nodes::default(),
            acts: Nodes::default(),
            hair: Strands::default(),
            scalp: Points::default(),
            combed: Guides::default(),
            swarm: Swarms::default(),
            clones: Copies::default(),
            letters: Types::default(),
            curve: Lines::default(),
            knots: Knots::default(),
            tints: Tints::default(),
            link: Link::default(),
            family: family::Family::default(),
            role: Role::default(),
            script: Text::default(),
            smooth,
            resting: false,
            hidden: false,
        }
    }

    pub fn modifiers(&self) -> &Modifiers {
        &self.modifiers
    }

    /// Malla en reposo y sin modificadores.
    pub fn base(&self) -> &Arc<Mesh> {
        &self.base
    }

    /// Si falla, el objeto no cambia.
    pub fn set_base(&mut self, base: Arc<Mesh>) -> Result<(), String> {
        let same = Arc::ptr_eq(&base, &self.base);
        self.modify(base, self.modifiers)?;
        if !same {
            self.settle();
        }
        Ok(())
    }

    /// Si falla, el objeto no cambia.
    pub fn set_modifiers(&mut self, modifiers: Modifiers) -> Result<(), String> {
        self.modify(self.base().clone(), modifiers)
    }

    pub fn is_unscaled(&self) -> bool {
        let s = self.transform.scale;
        [s.x, s.y, s.z].iter().all(|s| s.abs() == 1.0)
    }

    /// Pasa la escala a la malla y a los huesos, que se ven igual. Los ejes reflejados
    /// se quedan reflejados. Si falla, el objeto no cambia.
    pub fn apply_scale(&mut self) -> Result<(), String> {
        if !self.motion.is_empty() {
            return Err("está animado; quita antes sus claves".into());
        }
        let s = self.transform.scale;
        let by = |p: Vec3| vec3(p.x * s.x.abs(), p.y * s.y.abs(), p.z * s.z.abs());
        let base = self.base.with_positions(self.base.positions().iter().map(|&p| by(p)).collect())?;
        let old = self.bones.clone();
        let mut bones = old.to_vec();
        for bone in &mut bones {
            (bone.head, bone.tail) = (by(bone.head), by(bone.tail));
        }
        let modifiers = Modifiers { offset: by(self.modifiers.offset), ..self.modifiers };
        self.bones = Bones::from(bones);
        if let Err(error) = self.modify(Arc::new(base), modifiers) {
            self.bones = old;
            return Err(error);
        }
        self.grow_source(s);
        self.transform.scale = vec3(1f32.copysign(s.x), 1f32.copysign(s.y), 1f32.copysign(s.z));
        Ok(())
    }

    fn modify(&mut self, base: Arc<Mesh>, modifiers: Modifiers) -> Result<(), String> {
        let (posed, shown) = self.posed(&base);
        let mesh = if modifiers.is_active() { Arc::new(posed.modified(&modifiers)?) } else { posed };
        (self.base, self.mesh, self.shown) = (base, mesh, shown);
        self.modifiers = modifiers;
        Ok(())
    }

    /// Convierte el resultado de los modificadores en la malla que se edita.
    pub fn apply_modifiers(&mut self) {
        if self.modifiers.is_active() {
            self.settle();
        }
        if self.shown.is_empty() {
            (self.base, self.modifiers) = (self.mesh.clone(), Modifiers::default());
        } else if let Ok(rest) = self.base().modified(&self.modifiers) {
            // La postura se le vuelve a dar a la malla nueva.
            let _ = self.modify(Arc::new(rest), Modifiers::default());
        }
    }

    /// Pone una malla ya terminada: los modificadores estaban en ella y se quitan.
    pub fn replace_mesh(&mut self, mesh: Arc<Mesh>) -> Result<(), String> {
        self.settle();
        self.modify(mesh, Modifiers::default())
    }
}

/// Iguales también en lo que se ve.
impl PartialEq for Object {
    fn eq(&self, o: &Object) -> bool {
        let turns = |o: &Object| o.shown.iter().map(|b| b.turn).collect::<Vec<_>>();
        self.saves_like(o) && turns(self) == turns(o)
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct World {
    /// Posición del sol en radianes.
    pub sun_azimuth: f32,
    pub sun_elevation: f32,
    pub sun_strength: f32,
    pub sky_strength: f32,
    pub sky: Sky,
    /// Partículas en el aire respecto a un día claro; solo con `Sky::Air`.
    pub haze: f32,
    /// Hacia abajo, en metros por segundo al cuadrado.
    pub gravity: f32,
    /// En metros por segundo, hacia donde sopla.
    pub wind: f32,
    pub wind_azimuth: f32,
    /// El objetivo de la cámara y el acabado de la imagen.
    pub lens: Lens,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u32)]
pub enum Sky {
    /// Degradado que no depende del sol.
    #[default]
    Plain,
    /// Atmósfera real: el color depende de la altura del sol.
    Air,
}

impl Default for World {
    fn default() -> Self {
        World {
            sun_azimuth: -0.7,
            sun_elevation: 0.7,
            sun_strength: 3.0,
            sky_strength: 0.8,
            sky: Sky::Plain,
            haze: 1.0,
            gravity: 9.81,
            wind: 0.0,
            wind_azimuth: 0.0,
            lens: Lens::default(),
        }
    }
}

impl World {
    /// Dirección unitaria hacia el sol.
    pub fn sun_direction(&self) -> Vec3 {
        let (sa, ca) = self.sun_azimuth.sin_cos();
        let (se, ce) = self.sun_elevation.sin_cos();
        vec3(sa * ce, se, ca * ce)
    }
}

/// Los objetos se comparten entre pasos del historial y se copian al modificarlos.
#[derive(Clone, Debug, Default)]
#[repr(C)]
pub struct Scene {
    pub objects: Objects,
    pub world: World,
    pub timeline: Timeline,
    next_id: u32,
}

impl PartialEq for Scene {
    fn eq(&self, o: &Scene) -> bool {
        self.saves_like(o) && (self.objects.is(&o.objects) || self.objects.iter().zip(&o.objects).all(|(a, b)| a == b))
    }
}

impl Scene {
    pub fn add(&mut self, name: &str, mesh: Arc<Mesh>, smooth: bool) -> &mut Object {
        self.insert(Object::new(mesh, smooth), name)
    }

    /// Caja en el mundo que contiene los objetos indicados.
    pub fn bounds<'a>(objects: impl IntoIterator<Item = &'a Shared>) -> Option<(Vec3, Vec3)> {
        objects
            .into_iter()
            .filter_map(|o| {
                let (lo, hi) = o.mesh.bounds()?;
                let m = o.transform.matrix();
                (0..8)
                    .map(|i| {
                        m.point(vec3(
                            if i & 1 == 0 { lo.x } else { hi.x },
                            if i & 2 == 0 { lo.y } else { hi.y },
                            if i & 4 == 0 { lo.z } else { hi.z },
                        ))
                    })
                    .map(|p| (p, p))
                    .reduce(|a, b| (a.0.min(b.0), a.1.max(b.1)))
            })
            .reduce(|a, b| (a.0.min(b.0), a.1.max(b.1)))
    }
}
