//! Escena con selección e historial. Los lleva el núcleo en Zig
//! (`crates/kernels/native/scene.zig`).

use crate::store::NONE;
use crate::{ObjectId, Scene};
use std::collections::HashSet;
use std::ptr::null_mut;

/// Geometría que puede retener el historial. El último paso se conserva siempre.
const MAX_BYTES: usize = if cfg!(test) { 1 << 20 } else { 512 << 20 };

/// Cada paso del historial guarda la escena entera, lo que cuesta poco porque los
/// objetos que no cambian se comparten. Es la estructura `Document` del núcleo.
#[repr(C)]
pub struct Document {
    pub scene: Scene,
    /// Como se guardó por última vez.
    saved: Scene,
    /// Pasos y selección.
    history: *mut u8,
    max_bytes: usize,
    frame: f32,
    /// Se muestra en reposo mientras se edita.
    resting: u32,
}

// Los `Arc` que hay dentro de estas estructuras son para el núcleo ocho bytes que solo
// mueve; los copia y los suelta por medio de `Hooks`.
#[allow(improper_ctypes)]
unsafe extern "C" {
    fn edilpir_document_open(document: *mut Document);
    fn edilpir_document_close(document: *mut Document);
    fn edilpir_document_checkpoint(document: *mut Document);
    fn edilpir_document_rollback(document: *mut Document);
    fn edilpir_document_undo(document: *mut Document) -> bool;
    fn edilpir_document_redo(document: *mut Document) -> bool;
    fn edilpir_document_steps(document: *const Document) -> usize;
    fn edilpir_document_frame(document: *mut Document, frame: f32);
    fn edilpir_document_select(document: *mut Document, ids: *const ObjectId, count: usize);
    fn edilpir_document_toggle(document: *mut Document, id: u32);
    fn edilpir_document_active(document: *const Document) -> u32;
    fn edilpir_document_selected(document: *mut Document, count: *mut usize) -> *const ObjectId;
}

// SAFETY: el historial es suyo, y lo que contiene se puede llevar a otro hilo.
unsafe impl Send for Document {}

impl Default for Document {
    fn default() -> Self {
        Document::new(Scene::default())
    }
}

impl Drop for Document {
    fn drop(&mut self) {
        // SAFETY: se cierra una vez; las escenas se sueltan después.
        unsafe { edilpir_document_close(self) };
    }
}

// En todas las llamadas el documento está abierto y es la misma estructura en los
// dos lados: `Object::new` comprueba los tamaños.
impl Document {
    /// Documento sin cambios pendientes de guardar.
    pub fn new(scene: Scene) -> Document {
        let saved = scene.clone();
        let mut document =
            Document { scene, saved, history: null_mut(), max_bytes: MAX_BYTES, frame: 0.0, resting: NONE };
        // SAFETY: crea el historial, que se suelta en `drop`.
        unsafe { edilpir_document_open(&mut document) };
        document
    }

    /// Documento con todo por guardar, como el que se recupera de una copia.
    pub fn unsaved(scene: Scene) -> Document {
        let mut document = Document::new(scene);
        document.saved = Scene::default();
        document
    }

    /// Fotograma en el que están colocados los objetos animados.
    pub fn frame(&self) -> f32 {
        self.frame
    }

    fn resting(&self) -> Option<ObjectId> {
        (self.resting != NONE).then_some(ObjectId(self.resting))
    }

    /// Pasa a otro fotograma. No es un cambio que haya que guardar o deshacer.
    pub fn set_frame(&mut self, frame: f32) {
        // SAFETY: véase la nota de este bloque.
        unsafe { edilpir_document_frame(self, frame) };
        self.scene.refresh(self.resting());
    }

    /// Muestra un objeto en reposo, o todos en su postura.
    pub fn rest(&mut self, id: Option<ObjectId>) {
        if self.resting() != id {
            self.resting = id.map_or(NONE, |id| id.0);
            self.scene.refresh(id);
        }
    }

    /// Llamar justo antes de modificar la escena.
    pub fn checkpoint(&mut self) {
        // SAFETY: véase la nota de este bloque.
        unsafe { edilpir_document_checkpoint(self) };
    }

    /// Descarta los cambios hechos desde el último `checkpoint`.
    pub fn rollback(&mut self) {
        // SAFETY: véase la nota de este bloque.
        unsafe { edilpir_document_rollback(self) };
        self.scene.refresh(self.resting());
    }

    pub fn undo(&mut self) -> bool {
        // SAFETY: véase la nota de este bloque.
        let done = unsafe { edilpir_document_undo(self) };
        self.scene.refresh(self.resting());
        done
    }

    pub fn redo(&mut self) -> bool {
        // SAFETY: véase la nota de este bloque.
        let done = unsafe { edilpir_document_redo(self) };
        self.scene.refresh(self.resting());
        done
    }

    /// Cuántos pasos se pueden deshacer.
    pub fn steps(&self) -> usize {
        // SAFETY: véase la nota de este bloque.
        unsafe { edilpir_document_steps(self) }
    }

    pub fn select(&mut self, id: Option<ObjectId>) {
        self.select_all(id);
    }

    /// Selecciona varios; el último queda como activo.
    pub fn select_all(&mut self, ids: impl IntoIterator<Item = ObjectId>) {
        let ids: Vec<ObjectId> = ids.into_iter().collect();
        // SAFETY: véase la nota de este bloque; la lista se copia.
        unsafe { edilpir_document_select(self, ids.as_ptr(), ids.len()) };
    }

    /// Suma un objeto a la selección, o lo quita si ya estaba.
    pub fn toggle(&mut self, id: ObjectId) {
        // SAFETY: véase la nota de este bloque.
        unsafe { edilpir_document_toggle(self, id.0) };
    }

    /// Objeto activo: el último seleccionado que todavía existe.
    pub fn selection(&self) -> Option<ObjectId> {
        // SAFETY: véase la nota de este bloque.
        let id = unsafe { edilpir_document_active(self) };
        (id != NONE).then_some(ObjectId(id))
    }

    /// Todos los objetos seleccionados que existen.
    pub fn selected(&self) -> HashSet<ObjectId> {
        let mut count = 0;
        // SAFETY: véase la nota de este bloque. La lista está en el historial, que
        // solo se usa desde el hilo del documento, y se copia antes de otra llamada.
        unsafe {
            let ids = edilpir_document_selected(std::ptr::from_ref(self).cast_mut(), &mut count);
            if count == 0 { HashSet::new() } else { std::slice::from_raw_parts(ids, count).iter().copied().collect() }
        }
    }

    pub fn has_unsaved_changes(&self) -> bool {
        !self.scene.saves_like(&self.saved)
    }

    pub fn mark_saved(&mut self) {
        self.saved = self.scene.clone();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use edilpir_geometry::{Mesh, cube};
    use std::sync::Arc;
    use edilpir_math::Vec3;

    #[test]
    fn undo_redo_and_unsaved_state() {
        let mut doc = Document::default();
        doc.checkpoint();
        let id = doc.scene.add("Cubo", Arc::new(cube(1.0)), false).id;
        doc.select(Some(id));
        doc.mark_saved();

        doc.checkpoint();
        doc.scene.get_mut(id).unwrap().transform.position.x = 5.0;
        assert!(doc.has_unsaved_changes());
        assert!(doc.undo());
        assert_eq!(doc.scene.get(id).unwrap().transform.position.x, 0.0);
        assert!(!doc.has_unsaved_changes());
        assert!(doc.undo());
        assert!(doc.scene.objects.is_empty() && doc.selection().is_none());
        assert!(!doc.undo());
        assert!(doc.redo() && doc.redo() && !doc.redo());
        assert_eq!(doc.scene.get(id).unwrap().transform.position.x, 5.0);
        assert_eq!(doc.selection(), Some(id));
    }

    #[test]
    fn several_objects_can_be_selected() {
        let mut doc = Document::default();
        let mesh = Arc::new(cube(1.0));
        let [a, b, c] = [(); 3].map(|_| doc.scene.add("Cubo", mesh.clone(), false).id);
        doc.select_all([a, b]);
        doc.toggle(c);
        assert_eq!((doc.selection(), doc.selected().len()), (Some(c), 3));
        doc.checkpoint();
        doc.scene.objects.retain(|o| o.id != c);
        // Al borrar el activo lo es el anterior; al deshacer, vuelve.
        assert_eq!((doc.selection(), doc.selected()), (Some(b), HashSet::from([a, b])));
        doc.toggle(b);
        assert_eq!(doc.selection(), Some(a));
        assert!(doc.undo());
        assert_eq!(doc.selection(), Some(c));
    }

    #[test]
    fn history_has_a_memory_limit() {
        let mut doc = Document::default();
        let id = doc.scene.add("Malla", Arc::new(cube(1.0)), false).id;
        let big = 40_000 / 12;
        for _ in 0..40 {
            doc.checkpoint();
            let mesh = Mesh::new(vec![Vec3::ZERO; big], Vec::new()).unwrap();
            doc.scene.get_mut(id).unwrap().set_base(Arc::new(mesh)).unwrap();
        }
        assert!((20..30).contains(&doc.steps()), "{}", doc.steps());
    }

    #[test]
    fn ids_and_names_are_unique() {
        let mut scene = Scene::default();
        let mesh = Arc::new(cube(1.0));
        let a = scene.add("Cubo", mesh, false).id;
        let b = scene.duplicate(a).unwrap();
        let c = scene.duplicate(b).unwrap();
        let names: Vec<_> = scene.objects.iter().map(|o| o.name.as_str()).collect();
        assert_eq!(names, ["Cubo", "Cubo.001", "Cubo.002"]);
        assert!(a != b && b != c);
    }
}
