//! Lo que hace un objeto cuando se juega, programado. El texto va dentro del proyecto.

use crate::{Object, Text};

/// En qué está escrito. En el orden de los botones del panel (`crates/kernels/native/side.zig`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Tongue {
    C,
    Zig,
    /// Ensamblador.
    Machine,
}

impl Tongue {
    pub const ALL: [Tongue; 3] = [Tongue::C, Tongue::Zig, Tongue::Machine];

    /// La letra con la que se guarda.
    fn letter(self) -> char {
        ['c', 'z', 's'][self as usize]
    }

    /// Cómo acaban sus archivos.
    pub fn suffix(self) -> &'static str {
        ["c", "zig", "S"][self as usize]
    }
}

impl Object {
    pub fn script(&self) -> Option<(Tongue, &str)> {
        let letter = self.script.chars().next()?;
        let tongue = Tongue::ALL.into_iter().find(|t| t.letter() == letter)?;
        Some((tongue, &self.script.as_str()[1..]))
    }

    pub fn set_script(&mut self, script: Option<(Tongue, &str)>) {
        self.script = match script {
            Some((tongue, text)) => format!("{}{text}", tongue.letter()).as_str().into(),
            None => Text::default(),
        };
    }

    /// El de otro, sin copiarlo.
    pub fn share_script(&mut self, from: &Object) {
        self.script = from.script.clone();
    }

    /// Si los dos hacen lo mismo, o ninguno hace nada.
    pub fn has_script_of(&self, other: &Object) -> bool {
        self.script == other.script
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Scene, format};
    use edilpir_geometry::cube;
    use std::sync::Arc;

    #[test]
    fn is_kept_with_the_project_once() {
        let mut scene = Scene::default();
        let long = "// ñ\n".repeat(500);
        for i in 0..20 {
            let o = scene.add("Uno", Arc::new(cube(1.0)), false);
            o.set_script((i != 3).then_some((Tongue::ALL[i / 10], &long)));
        }
        let data = format::encode(&scene);
        assert!(data.len() < 25_000, "{}", data.len());
        let back = format::decode(&data).unwrap();
        assert!(format::encode(&back) == data);
        assert!(back.objects[3].script().is_none());
        assert_eq!(back.objects[12].script(), Some((Tongue::Zig, &long[..])));
        let mut other = scene.clone();
        other.get_mut(crate::ObjectId(5)).unwrap().set_script(None);
        assert!(!other.saves_like(&scene));
    }
}
