//! Lo que guarda el núcleo en Zig (`crates/kernels/native/scene.zig` y `track.zig`),
//! visto desde Rust: las mismas estructuras, con sus dueños.
//!
//! Todas las listas tienen varios dueños y se copian al cambiarlas. Un tipo de aquí
//! equivale a una referencia, que se suelta al destruirlo.

use crate::rig::{Painted, Skin};
use crate::{Object, ObjectId, Scene, Texture};
use edilpir_geometry::Mesh;
use edilpir_math::Vec3;
use std::fmt;
use std::mem::{ManuallyDrop, offset_of, size_of};
use std::ops::{Deref, DerefMut};
use std::ptr::null_mut;
use std::sync::atomic::AtomicU32;
use std::sync::{Arc, Once};

/// Hueso sin padre, u objeto que no hay.
pub(crate) const NONE: u32 = u32::MAX;

/// Las claves de una pista tal como están guardadas.
#[repr(C)]
pub(crate) struct Keys {
    pub frames: *const f32,
    pub values: *const f32,
    pub eases: *const u32,
    pub slopes: *const f32,
    pub fixed: *const u32,
    pub count: usize,
}

#[repr(C)]
struct Hooks {
    share: extern "C" fn(u32, *const usize) -> usize,
    drop: extern "C" fn(u32, *mut usize),
    bytes: extern "C" fn(u32, *const usize, *const usize) -> usize,
}

type RawTrack = *mut u8;

// Los `Arc` que hay dentro de estas estructuras son para el núcleo ocho bytes que solo
// mueve; los copia y los suelta por medio de `Hooks`.
#[allow(improper_ctypes)]
unsafe extern "C" {
    fn edilpir_scene_hooks(table: *const Hooks);
    fn edilpir_scene_sizes(out: *mut [usize; 7]);

    fn edilpir_text(bytes: *const u8, len: usize) -> Raw<u8>;
    fn edilpir_text_retain(text: *const Raw<u8>) -> Raw<u8>;
    fn edilpir_text_release(text: *mut Raw<u8>);
    fn edilpir_bones(from: *const Bone, count: usize) -> Raw<Bone>;
    fn edilpir_bones_retain(bones: *const Raw<Bone>) -> Raw<Bone>;
    fn edilpir_bones_release(bones: *mut Raw<Bone>);
    fn edilpir_bones_own(bones: *mut Raw<Bone>);

    fn edilpir_track_retain(track: *const RawTrack) -> RawTrack;
    fn edilpir_track_release(track: *mut RawTrack);
    pub(crate) fn edilpir_track_view(track: *const RawTrack, out: *mut Keys);
    pub(crate) fn edilpir_track_equal(a: *const RawTrack, b: *const RawTrack) -> bool;
    pub(crate) fn edilpir_track_set(track: *mut RawTrack, frame: u32, value: *const f32, width: usize);
    pub(crate) fn edilpir_track_set_ease(track: *mut RawTrack, frame: u32, ease: u32);
    pub(crate) fn edilpir_track_remove(track: *mut RawTrack, frame: u32) -> bool;
    pub(crate) fn edilpir_track_shift(track: *mut RawTrack, from: u32, to: u32) -> bool;
    pub(crate) fn edilpir_track_slide(track: *mut RawTrack, by: i32);
    pub(crate) fn edilpir_track_grow(track: *mut RawTrack, value: usize, by: f32);
    pub(crate) fn edilpir_track_at(track: *const RawTrack, at: f32, out: *mut f32, width: usize) -> bool;
    pub(crate) fn edilpir_track_find(track: *const RawTrack, frame: u32) -> usize;
    pub(crate) fn edilpir_track_before(track: *const RawTrack, frame: u32) -> usize;
    pub(crate) fn edilpir_track_set_slope(track: *mut RawTrack, frame: u32, value: usize, side: usize, slope: f32);
    pub(crate) fn edilpir_track_set_value(track: *mut RawTrack, frame: u32, value: usize, to: f32);

    fn edilpir_object(from: *const Node) -> *mut Node;
    fn edilpir_object_copy(object: *const Node) -> *mut Node;
    fn edilpir_object_retain(object: *mut Node) -> *mut Node;
    fn edilpir_object_release(object: *mut Node);
    fn edilpir_object_own(slot: *mut *mut Node) -> *mut Node;
    fn edilpir_object_saves_like(a: *const Node, b: *const Node) -> bool;
    fn edilpir_object_stale(object: *const Node, resting: bool) -> bool;
    fn edilpir_object_key(object: *mut Node, frame: u32);
    fn edilpir_object_key_bones(object: *mut Node, frame: u32);
    fn edilpir_object_turn(object: *mut Node, turns: *const Vec3, count: usize, frame: u32);
    fn edilpir_object_ease(object: *mut Node, frame: u32, ease: u32);
    fn edilpir_object_shift(object: *mut Node, from: u32, to: u32);
    fn edilpir_object_unkey(object: *mut Node, frame: u32) -> bool;

    fn edilpir_objects_copy(objects: *const Objects) -> ManuallyDrop<Objects>;
    fn edilpir_objects_own(objects: *mut Objects);
    fn edilpir_objects_free(objects: *mut Objects);
    fn edilpir_objects_push(objects: *mut Objects, object: *mut Node);
    fn edilpir_objects_keep(objects: *mut Objects, keep: *const bool);
    fn edilpir_scene_find(scene: *const Scene, id: u32) -> usize;
    fn edilpir_scene_add(scene: *mut Scene, from: *const Node, name: *const u8, len: usize);
    fn edilpir_scene_adopt(scene: *mut Scene, from: *const Node, plain: bool) -> u32;
    fn edilpir_scene_saves_like(a: *const Scene, b: *const Scene) -> bool;
    fn edilpir_scene_place(scene: *mut Scene, frame: f32);
    fn edilpir_scene_stale(scene: *const Scene, from: usize, rest: u32) -> usize;
}

// ------------------------------------------------- referencias a lo que es de Rust

/// Llama a `f` con el tipo de Rust al que corresponde cada clase de referencia.
macro_rules! by_kind {
    ($kind:expr, $token:expr, $f:expr) => {
        match $kind {
            0 => $f($token.cast::<Arc<Mesh>>()) as usize,
            1 => $f($token.cast::<Option<Arc<Texture>>>()) as usize,
            2 => $f($token.cast::<Option<Arc<Skin>>>()) as usize,
            _ => $f($token.cast::<Option<Arc<Painted>>>()) as usize,
        }
    };
}

extern "C" fn share(kind: u32, from: *const usize) -> usize {
    fn copy<T: Clone>(from: *const T) -> usize {
        const { assert!(size_of::<T>() == size_of::<usize>()) };
        // SAFETY: el núcleo solo mueve estos valores, sin tocarlos, y devuelve cada
        // uno con su clase. El tamaño está comprobado.
        unsafe { std::mem::transmute_copy(&ManuallyDrop::new((*from).clone())) }
    }
    by_kind!(kind, from, copy)
}

extern "C" fn release(kind: u32, token: *mut usize) {
    fn end<T>(token: *mut T) -> usize {
        // SAFETY: el núcleo la suelta una sola vez y no vuelve a usarla.
        unsafe { token.drop_in_place() };
        0
    }
    by_kind!(kind, token, end);
}

extern "C" fn bytes(kind: u32, token: *const usize, before: *const usize) -> usize {
    // SAFETY: el núcleo la llama con valores vivos, cada uno con su clase; el segundo
    // puede ser nulo.
    unsafe {
        match kind {
            0 => (*token.cast::<Arc<Mesh>>()).bytes(before.cast::<Arc<Mesh>>().as_ref().map(|m| &**m)),
            3 => {
                let before = before.cast::<Option<Arc<Painted>>>().as_ref().and_then(|p| p.as_deref());
                (*token.cast::<Option<Arc<Painted>>>()).as_ref().map_or(0, |p| p.bytes(before))
            }
            _ => 0,
        }
    }
}

/// Presenta los dos lados. Todo objeto pasa antes por aquí.
fn connect() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let mut sizes = [0; 7];
        // SAFETY: la tabla se copia y `sizes` tiene el tamaño que se espera.
        unsafe {
            edilpir_scene_hooks(&Hooks { share, drop: release, bytes });
            edilpir_scene_sizes(&mut sizes);
        }
        let own = [
            size_of::<Node>(),
            size_of::<Bone>(),
            size_of::<Scene>(),
            size_of::<crate::Document>(),
            offset_of!(Node, object),
            offset_of!(Node, object) + offset_of!(Object, transform),
            offset_of!(Node, object) + offset_of!(Object, resting),
        ];
        assert_eq!(own, sizes, "las estructuras no coinciden con las del núcleo");
    });
}

// ------------------------------------------------------------- textos y huesos

#[repr(C)]
#[derive(Clone, Copy)]
struct Raw<T> {
    items: *mut T,
    len: usize,
}

impl<T> Raw<T> {
    fn slice(&self) -> &[T] {
        // SAFETY: si no es nula, apunta a `len` elementos que nadie cambia mientras
        // haya otros dueños.
        if self.items.is_null() { &[] } else { unsafe { std::slice::from_raw_parts(self.items, self.len) } }
    }
}

/// Lista que no cambia, de elementos sin dueños.
#[repr(transparent)]
pub(crate) struct Plain<T: Copy>(Raw<T>);

pub(crate) type Points = Plain<Vec3>;
pub(crate) type Nodes = Plain<edilpir_kernels::shader::Node>;
/// Una descripción, o ninguna.
pub(crate) type Strands = Plain<edilpir_kernels::hair::Hair>;
pub(crate) type Guides = Plain<edilpir_kernels::hair::Guide>;
/// Una descripción, o ninguna.
pub(crate) type Swarms = Plain<edilpir_kernels::swarm::Swarm>;
/// Una descripción, o ninguna.
pub(crate) type Copies = Plain<edilpir_kernels::clones::Clones>;
/// Una descripción, o ninguna.
pub(crate) type Lines = Plain<edilpir_kernels::curve::Curve>;
pub(crate) type Knots = Plain<edilpir_kernels::curve::Knot>;
pub(crate) type Samples = Plain<i16>;
pub(crate) type Bytes = Plain<u8>;
/// Una descripción, o ninguna.
pub(crate) type Types = Plain<edilpir_kernels::files::Letters>;

impl<T: Copy> Plain<T> {
    /// Los mismos bytes: el núcleo solo necesita saber cuántos son.
    fn bytes(&self) -> Raw<u8> {
        Raw { items: self.0.items.cast(), len: self.0.len * size_of::<T>() }
    }
}

impl<T: Copy> From<&[T]> for Plain<T> {
    fn from(list: &[T]) -> Plain<T> {
        const { assert!(align_of::<T>() <= 16) };
        // SAFETY: se copian; el núcleo alinea a 16.
        let raw = unsafe { edilpir_text(list.as_ptr().cast(), size_of_val(list)) };
        Plain(Raw { items: raw.items.cast(), len: list.len() })
    }
}

impl<T: Copy> Default for Plain<T> {
    fn default() -> Self {
        Plain(Raw { items: null_mut(), len: 0 })
    }
}

impl<T: Copy> Deref for Plain<T> {
    type Target = [T];

    fn deref(&self) -> &[T] {
        self.0.slice()
    }
}

impl<T: Copy> AsRef<[T]> for Plain<T> {
    fn as_ref(&self) -> &[T] {
        self
    }
}

impl<T: Copy> Clone for Plain<T> {
    fn clone(&self) -> Plain<T> {
        // SAFETY: es una lista viva.
        unsafe { edilpir_text_retain(&self.bytes()) };
        Plain(self.0)
    }
}

impl<T: Copy> Drop for Plain<T> {
    fn drop(&mut self) {
        // SAFETY: suelta nuestra referencia, una vez.
        unsafe { edilpir_text_release(&mut self.bytes()) };
    }
}

impl<T: Copy + fmt::Debug> fmt::Debug for Plain<T> {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        (**self).fmt(f)
    }
}

// SAFETY: la cuenta de dueños es atómica y nadie cambia lo compartido.
unsafe impl<T: Copy + Send + Sync> Send for Plain<T> {}
unsafe impl<T: Copy + Send + Sync> Sync for Plain<T> {}

impl<T: Copy + PartialEq> PartialEq for Plain<T> {
    fn eq(&self, o: &Plain<T>) -> bool {
        std::ptr::eq(self.0.items, o.0.items) && self.0.len == o.0.len || self[..] == o[..]
    }
}

/// Nombre.
#[derive(Clone, Default)]
#[repr(transparent)]
pub struct Text(Plain<u8>);

impl From<&str> for Text {
    fn from(text: &str) -> Text {
        Text(text.as_bytes().into())
    }
}

impl Text {
    pub fn as_str(&self) -> &str {
        // SAFETY: el núcleo solo guarda bytes que han venido de un `str` o los corta
        // y alarga en caracteres ASCII.
        unsafe { std::str::from_utf8_unchecked(&self.0) }
    }
}

impl Deref for Text {
    type Target = str;

    fn deref(&self) -> &str {
        self.as_str()
    }
}

impl PartialEq for Text {
    fn eq(&self, o: &Text) -> bool {
        self.as_str() == o.as_str()
    }
}

impl fmt::Debug for Text {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        self.as_str().fmt(f)
    }
}

impl fmt::Display for Text {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str(self)
    }
}

/// Claves de `N` valores, en orden y sin fotogramas repetidos.
#[repr(transparent)]
pub struct Track<const N: usize>(pub(crate) RawTrack);

impl<const N: usize> Default for Track<N> {
    fn default() -> Self {
        const { assert!(N > 0 && N <= 16) };
        Track(null_mut())
    }
}

impl<const N: usize> Clone for Track<N> {
    fn clone(&self) -> Self {
        // SAFETY: es una pista viva, o nula.
        Track(unsafe { edilpir_track_retain(&self.0) })
    }
}

impl<const N: usize> Drop for Track<N> {
    fn drop(&mut self) {
        // SAFETY: suelta nuestra referencia, una vez.
        unsafe { edilpir_track_release(&mut self.0) };
    }
}

// SAFETY: como en `Text`; para cambiarla hace falta `&mut`.
unsafe impl<const N: usize> Send for Track<N> {}
unsafe impl<const N: usize> Sync for Track<N> {}

/// Hueso, con su sitio en el objeto en reposo.
#[derive(Clone, Debug)]
#[repr(C)]
pub struct Bone {
    pub name: Text,
    pub track: Track<3>,
    /// Alrededor de `head` gira; `tail` es la punta.
    pub head: Vec3,
    pub tail: Vec3,
    /// Postura actual, en ángulos de Euler. Si hay claves, la del fotograma.
    pub turn: Vec3,
    parent: u32,
}

impl Bone {
    /// En reposo. `parent` tiene que ir antes que él en la lista.
    pub fn new(name: &str, parent: Option<usize>, head: Vec3, tail: Vec3) -> Bone {
        let mut bone =
            Bone { name: name.into(), track: Track::default(), head, tail, turn: Vec3::ZERO, parent: NONE };
        bone.set_parent(parent);
        bone
    }

    pub fn parent(&self) -> Option<usize> {
        (self.parent != NONE).then_some(self.parent as usize)
    }

    pub fn set_parent(&mut self, parent: Option<usize>) {
        self.parent = parent.map_or(NONE, |p| p as u32);
    }
}

impl PartialEq for Bone {
    fn eq(&self, o: &Bone) -> bool {
        self.name == o.name
            && (self.parent, self.head, self.tail) == (o.parent, o.head, o.tail)
            && self.track == o.track
            // Con claves, el giro solo dice en qué fotograma se está.
            && (self.turn == o.turn || !self.track.is_empty())
    }
}

#[repr(transparent)]
pub(crate) struct Bones(Raw<Bone>);

impl Default for Bones {
    fn default() -> Self {
        Bones(Raw { items: null_mut(), len: 0 })
    }
}

impl From<Vec<Bone>> for Bones {
    fn from(bones: Vec<Bone>) -> Bones {
        let mut bones = ManuallyDrop::new(bones);
        // SAFETY: el núcleo se queda con los huesos, así que aquí solo se libera el
        // sitio que ocupaban.
        unsafe {
            let own = edilpir_bones(bones.as_ptr(), bones.len());
            drop(Vec::from_raw_parts(bones.as_mut_ptr().cast::<ManuallyDrop<Bone>>(), bones.len(), bones.capacity()));
            Bones(own)
        }
    }
}

impl Deref for Bones {
    type Target = [Bone];

    fn deref(&self) -> &[Bone] {
        self.0.slice()
    }
}

impl DerefMut for Bones {
    fn deref_mut(&mut self) -> &mut [Bone] {
        // SAFETY: tras `own` somos el único dueño.
        unsafe {
            edilpir_bones_own(&mut self.0);
            if self.0.items.is_null() { &mut [] } else { std::slice::from_raw_parts_mut(self.0.items, self.0.len) }
        }
    }
}

impl Clone for Bones {
    fn clone(&self) -> Bones {
        // SAFETY: es una lista viva.
        Bones(unsafe { edilpir_bones_retain(&self.0) })
    }
}

impl Drop for Bones {
    fn drop(&mut self) {
        // SAFETY: suelta nuestra referencia, una vez.
        unsafe { edilpir_bones_release(&mut self.0) };
    }
}

impl fmt::Debug for Bones {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        (**self).fmt(f)
    }
}

// SAFETY: como en `Text`.
unsafe impl Send for Bones {}
unsafe impl Sync for Bones {}

// ------------------------------------------------------------------- objetos

/// Un objeto con la cuenta de sus dueños.
#[repr(C)]
struct Node {
    refs: AtomicU32,
    object: Object,
}

/// Referencia a un objeto. Para cambiarlo, `Shared::make_mut`.
#[repr(transparent)]
pub struct Shared(*mut Node);

impl Shared {
    pub(crate) fn new(object: Object) -> Shared {
        connect();
        let node = ManuallyDrop::new(Node { refs: AtomicU32::new(1), object });
        // SAFETY: el núcleo se queda con lo que hay en `node`, que aquí no se destruye.
        Shared(unsafe { edilpir_object(&*node) })
    }

    /// Si otros usan el objeto, antes hace una copia para este.
    pub fn make_mut(this: &mut Shared) -> &mut Object {
        // SAFETY: tras la llamada somos el único dueño.
        unsafe { &mut (*edilpir_object_own(&mut this.0)).object }
    }
}

impl Deref for Shared {
    type Target = Object;

    fn deref(&self) -> &Object {
        // SAFETY: vive mientras tengamos la referencia.
        unsafe { &(*self.0).object }
    }
}

impl Clone for Shared {
    fn clone(&self) -> Shared {
        // SAFETY: es un objeto vivo.
        Shared(unsafe { edilpir_object_retain(self.0) })
    }
}

impl Drop for Shared {
    fn drop(&mut self) {
        // SAFETY: suelta nuestra referencia, una vez.
        unsafe { edilpir_object_release(self.0) };
    }
}

impl PartialEq for Shared {
    fn eq(&self, o: &Shared) -> bool {
        self.0 == o.0 || **self == **o
    }
}

impl fmt::Debug for Shared {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        (**self).fmt(f)
    }
}

// SAFETY: como en `Text`; mallas e imágenes también se pueden compartir entre hilos.
unsafe impl Send for Shared {}
unsafe impl Sync for Shared {}

impl Object {
    /// La entrada del núcleo. Todos los objetos que se pueden alcanzar desde fuera
    /// de este crate están dentro de un `Node`.
    fn node(&self) -> *const Node {
        std::ptr::from_ref(self).wrapping_byte_sub(offset_of!(Node, object)).cast()
    }

    fn node_mut(&mut self) -> *mut Node {
        std::ptr::from_mut(self).wrapping_byte_sub(offset_of!(Node, object)).cast()
    }

    /// Una copia aparte, que comparte las mallas y las imágenes.
    pub fn copy(&self) -> Shared {
        // SAFETY: véase `node`.
        Shared(unsafe { edilpir_object_copy(self.node()) })
    }

    /// Si al guardarlos darían lo mismo, aunque estén en otra postura.
    pub(crate) fn saves_like(&self, o: &Object) -> bool {
        // SAFETY: véase `node`.
        unsafe { edilpir_object_saves_like(self.node(), o.node()) }
    }

    /// Si la malla que se ve no corresponde a la postura.
    pub(crate) fn is_stale(&self, resting: bool) -> bool {
        // SAFETY: véase `node`.
        unsafe { edilpir_object_stale(self.node(), resting) }
    }

    /// Pone una clave con la posición, el giro y la escala actuales.
    pub fn set_key(&mut self, frame: u32) {
        // SAFETY: véase `node`; con `&mut` es nuestro.
        unsafe { edilpir_object_key(self.node_mut(), frame) };
    }

    /// Cómo se sale de la clave que precede a un fotograma.
    pub fn set_ease(&mut self, frame: u32, ease: crate::Ease) {
        // SAFETY: véase `set_key`.
        unsafe { edilpir_object_ease(self.node_mut(), frame, ease as u32) };
    }

    /// Cambia de sitio las claves de un fotograma.
    pub fn shift_key(&mut self, from: u32, to: u32) {
        // SAFETY: véase `set_key`.
        unsafe { edilpir_object_shift(self.node_mut(), from, to) };
    }

    /// Devuelve si había una clave en ese fotograma.
    pub fn remove_key(&mut self, frame: u32) -> bool {
        // SAFETY: véase `set_key`.
        unsafe { edilpir_object_unkey(self.node_mut(), frame) }
    }

    pub(crate) fn key_turns(&mut self, frame: u32) {
        // SAFETY: véase `set_key`.
        unsafe { edilpir_object_key_bones(self.node_mut(), frame) };
    }

    pub(crate) fn set_turns(&mut self, turns: &[Vec3], frame: u32) {
        // SAFETY: véase `set_key`; el núcleo no lee más giros de los que hay.
        unsafe { edilpir_object_turn(self.node_mut(), turns.as_ptr(), turns.len(), frame) };
    }
}

/// Los objetos de una escena, en orden.
#[repr(C)]
pub struct Objects {
    items: *mut Shared,
    len: usize,
    room: usize,
}

impl Default for Objects {
    fn default() -> Self {
        connect();
        Objects { items: null_mut(), len: 0, room: 0 }
    }
}

impl Objects {
    /// Si son la misma lista, sin mirar lo que contiene.
    pub(crate) fn is(&self, o: &Objects) -> bool {
        self.items == o.items && self.len == o.len
    }

    pub fn push(&mut self, object: Shared) {
        // SAFETY: el núcleo se queda con la referencia.
        unsafe { edilpir_objects_push(self, ManuallyDrop::new(object).0) };
    }

    /// Quita los que no cumplan la condición.
    pub fn retain(&mut self, keep: impl FnMut(&Shared) -> bool) {
        let marks: Vec<bool> = self.iter().map(keep).collect();
        // SAFETY: hay una marca por objeto.
        unsafe { edilpir_objects_keep(self, marks.as_ptr()) };
    }
}

impl Deref for Objects {
    type Target = [Shared];

    fn deref(&self) -> &[Shared] {
        // SAFETY: apunta a `len` referencias, que son lo mismo que `Shared`.
        if self.items.is_null() { &[] } else { unsafe { std::slice::from_raw_parts(self.items, self.len) } }
    }
}

impl DerefMut for Objects {
    fn deref_mut(&mut self) -> &mut [Shared] {
        // SAFETY: es una lista viva, y tras la llamada somos el único dueño.
        unsafe { edilpir_objects_own(self) };
        // SAFETY: como en `deref`.
        if self.items.is_null() { &mut [] } else { unsafe { std::slice::from_raw_parts_mut(self.items, self.len) } }
    }
}

impl<'a> IntoIterator for &'a Objects {
    type Item = &'a Shared;
    type IntoIter = std::slice::Iter<'a, Shared>;

    fn into_iter(self) -> Self::IntoIter {
        self.iter()
    }
}

impl<'a> IntoIterator for &'a mut Objects {
    type Item = &'a mut Shared;
    type IntoIter = std::slice::IterMut<'a, Shared>;

    fn into_iter(self) -> Self::IntoIter {
        self.iter_mut()
    }
}

impl Clone for Objects {
    fn clone(&self) -> Objects {
        // SAFETY: la lista tiene un dueño más.
        ManuallyDrop::into_inner(unsafe { edilpir_objects_copy(self) })
    }
}

impl Drop for Objects {
    fn drop(&mut self) {
        // SAFETY: se llama una vez y deja la lista vacía.
        unsafe { edilpir_objects_free(self) };
    }
}

impl fmt::Debug for Objects {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        (**self).fmt(f)
    }
}

// SAFETY: sus elementos lo son.
unsafe impl Send for Objects {}
unsafe impl Sync for Objects {}

// --------------------------------------------------------------------- escena

impl Scene {
    fn find(&self, id: ObjectId) -> usize {
        // SAFETY: `Scene` es la misma estructura en los dos lados.
        unsafe { edilpir_scene_find(self, id.0) }
    }

    pub fn get(&self, id: ObjectId) -> Option<&Object> {
        self.objects.get(self.find(id)).map(|o| &**o)
    }

    /// Otra referencia a un objeto, tal como está ahora.
    pub fn share(&self, id: ObjectId) -> Option<Shared> {
        self.objects.get(self.find(id)).cloned()
    }

    pub fn get_mut(&mut self, id: ObjectId) -> Option<&mut Object> {
        let at = self.find(id);
        self.objects.get_mut(at).map(Shared::make_mut)
    }

    /// Añade un objeto, al que da número y un nombre libre.
    pub(crate) fn insert(&mut self, object: Object, name: &str) -> &mut Object {
        connect();
        let node = ManuallyDrop::new(Node { refs: AtomicU32::new(1), object });
        // SAFETY: el núcleo se queda con el objeto y copia el nombre.
        unsafe { edilpir_scene_add(self, &*node, name.as_ptr(), name.len()) };
        Shared::make_mut(self.objects.last_mut().unwrap())
    }

    pub fn duplicate(&mut self, id: ObjectId) -> Option<ObjectId> {
        let source = self.objects.get(self.find(id))?.clone();
        // SAFETY: `source` sigue vivo durante la llamada.
        let id = ObjectId(unsafe { edilpir_scene_adopt(self, source.0, true) });
        // El nombre de un texto es lo que dice.
        if let Some(copy) = self.get_mut(id).filter(|o| o.letters().is_some()) {
            copy.name = source.name.clone();
        }
        Some(id)
    }

    /// El número que tendrá el próximo objeto.
    pub fn next_id(&self) -> ObjectId {
        ObjectId(self.next_id)
    }

    /// Se guarda un número, que no tendrá ningún objeto nuevo.
    pub fn reserve(&mut self) -> ObjectId {
        self.next_id += 1;
        ObjectId(self.next_id - 1)
    }

    /// Añade un objeto de otra escena.
    pub fn adopt(&mut self, object: &Shared) -> ObjectId {
        // SAFETY: como en `duplicate`.
        ObjectId(unsafe { edilpir_scene_adopt(self, object.0, false) })
    }

    /// Si al guardarlas darían lo mismo.
    pub fn saves_like(&self, o: &Scene) -> bool {
        // SAFETY: véase `find`.
        unsafe { edilpir_scene_saves_like(self, o) }
    }

    /// Coloca los objetos y sus huesos, sin deformar las mallas.
    pub(crate) fn place(&mut self, frame: f32) {
        // SAFETY: véase `find`.
        unsafe { edilpir_scene_place(self, frame) };
    }

    /// El primer objeto desde `from` cuya malla hay que rehacer.
    pub(crate) fn next_stale(&self, from: usize, rest: Option<ObjectId>) -> Option<usize> {
        // SAFETY: véase `find`.
        let at = unsafe { edilpir_scene_stale(self, from, rest.map_or(NONE, |id| id.0)) };
        (at < self.objects.len()).then_some(at)
    }
}
