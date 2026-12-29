//! Textos con volumen: el texto es el nombre del objeto. La malla se guarda, así que el
//! proyecto se ve igual donde no esté la misma fuente.

use crate::store::Types;
use crate::{Object, ObjectId, Scene};
use edilpir_geometry::{Faces, Mesh};
use edilpir_kernels::files::build_letters;
pub use edilpir_kernels::files::Letters;
use edilpir_math::Vec3;
use std::sync::Arc;

fn mesh(font: &[u8], letters: &Letters, text: &str) -> Result<Mesh, String> {
    let (positions, corners, ends) = build_letters(font, letters, text).ok_or("no se puede usar esa letra")?;
    if ends.is_empty() {
        return Err("no hay nada que dibujar en ese texto".into());
    }
    Mesh::from_faces(Vec3::list(&positions), Faces::from_lists(corners, ends))
}

impl Scene {
    /// Añade un texto.
    pub fn add_letters(&mut self, font: &[u8], letters: Letters, text: &str) -> Result<ObjectId, String> {
        let letters = letters.clean();
        let object = self.add(text, Arc::new(mesh(font, &letters, text)?), false);
        object.letters = Types::from(&[letters][..]);
        // El nombre es lo que dice, aunque ya haya otro igual.
        object.name = text.into();
        Ok(object.id)
    }
}

impl Object {
    /// Cómo son sus letras, si es un texto y no se ha modelado a mano.
    pub fn letters(&self) -> Option<&Letters> {
        self.letters.first()
    }

    /// Rehace un texto con su nombre actual. Si falla, el objeto no cambia.
    pub fn set_letters(&mut self, font: &[u8], letters: Letters) -> Result<(), String> {
        let letters = letters.clean();
        self.set_base(Arc::new(mesh(font, &letters, &self.name)?))?;
        self.letters = Types::from(&[letters][..]);
        Ok(())
    }
}
