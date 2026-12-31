//! Lo que pasa de un proyecto a otro: lo copiado con Ctrl C y los materiales de cada uno.
//! Los dos se guardan como proyectos, junto a las preferencias.

use super::Editor;
use super::shelf::Stuff;
use edilpir_geometry::cube;
use edilpir_scene::{ObjectId, Scene};
use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::SystemTime;

const COPIED: &str = "copiado.edil";
const MINE: &str = "materiales.edil";

#[derive(Default)]
pub(super) struct Kept {
    /// Lo copiado, y de cuándo es su archivo: otra ventana puede haber copiado después.
    copied: Option<(Scene, Option<SystemTime>)>,
    /// Un cubo con cada material.
    mine: Scene,
    mine_time: Option<SystemTime>,
}

fn time_of(path: &PathBuf) -> Option<SystemTime> {
    std::fs::metadata(path).and_then(|m| m.modified()).ok()
}

impl Editor {
    /// Guarda los objetos elegidos, y los que dependen de ellos, para ponerlos aquí o en otro
    /// proyecto.
    pub(super) fn copy(&mut self) -> bool {
        let chosen = self.document.selected();
        if chosen.is_empty() {
            self.message = "Elige antes lo que quieras copiar".into();
            return false;
        }
        let scene = &self.document.scene;
        let ids = &chosen | &scene.descendants(&chosen);
        let mut copied = Scene::default();
        let count = copied.graft(scene, &ids).len();
        let file = self.start.folder().map(|f| f.join(COPIED));
        let mut time = None;
        self.message = match count {
            1 => "Copiado".into(),
            n => format!("{n} objetos copiados"),
        };
        if let Some(file) = file {
            let _ = file.parent().map(std::fs::create_dir_all);
            match edilpir_scene::save(&copied, &file) {
                Ok(()) => time = time_of(&file),
                Err(error) => self.message = format!("Copiado solo para esta ventana: {error}"),
            }
        }
        self.keep.copied = Some((copied, time));
        true
    }

    pub(super) fn cut_out(&mut self) {
        if self.copy() {
            self.delete();
            self.message = "Cortado".into();
        }
    }

    pub(super) fn paste(&mut self) {
        // Vale lo último que se haya copiado, aquí o en otra ventana.
        if let Some(file) = self.start.folder().map(|f| f.join(COPIED)) {
            let time = time_of(&file);
            if time.is_some() && self.keep.copied.as_ref().is_none_or(|(_, known)| *known != time) {
                match edilpir_scene::load(&file) {
                    Ok(scene) => self.keep.copied = Some((scene, time)),
                    Err(error) => return self.message = error,
                }
            }
        }
        let Some((copied, _)) = self.keep.copied.as_ref().filter(|(s, _)| !s.objects.is_empty()) else {
            return self.message = "No hay nada copiado".into();
        };
        let all: HashSet<ObjectId> = copied.objects.iter().map(|o| o.id).collect();
        self.document.checkpoint();
        let news = self.document.scene.graft(copied, &all);
        // Los hijos ya van detrás de sus padres.
        let tops: Vec<ObjectId> = news.iter().copied().filter(|&id| self.document.scene.get(id).is_some_and(|o| o.parent().is_none())).collect();
        self.document.select_all(tops);
        self.document.set_frame(self.document.frame());
        self.message = if news.len() == 1 { "Pegado".into() } else { format!("{} objetos pegados", news.len()) };
    }

    /// Los materiales propios, contando con los que haya guardado otra ventana.
    pub(super) fn my_materials(&mut self) -> Vec<(String, Stuff)> {
        if let Some(file) = self.start.folder().map(|f| f.join(MINE)) {
            let time = time_of(&file);
            if time.is_some() && time != self.keep.mine_time {
                self.keep.mine_time = time;
                match edilpir_scene::load(&file) {
                    Ok(scene) => self.keep.mine = scene,
                    Err(error) => self.message = error,
                }
            }
        }
        self.keep.mine.objects.iter().map(|o| (o.name.to_string(), Stuff::of(o))).collect()
    }

    fn write_mine(&mut self) {
        let Some(file) = self.start.folder().map(|f| f.join(MINE)) else { return };
        let _ = file.parent().map(std::fs::create_dir_all);
        match edilpir_scene::save(&self.keep.mine, &file) {
            Ok(()) => self.keep.mine_time = time_of(&file),
            Err(error) => self.message = error,
        }
    }

    /// Guarda en la biblioteca el material del objeto elegido.
    pub(super) fn keep_material(&mut self) {
        let known = self.my_materials();
        let chosen = self.document.selection().and_then(|id| self.document.scene.get(id));
        let Some((stuff, name)) = chosen.map(|o| (Stuff::of(o), o.name.to_string())) else {
            return self.message = "Elige antes el objeto que lo tiene".into();
        };
        if known.iter().any(|(_, own)| own.is(&stuff)) {
            return self.message = "Ese material ya está guardado".into();
        }
        let mesh = self.keep.mine.objects.first().map_or_else(|| Arc::new(cube(1.0)), |o| o.base().clone());
        let new = self.keep.mine.add(&name, mesh, false);
        if let Err(error) = stuff.put(new, 0) {
            let id = new.id;
            self.keep.mine.objects.retain(|o| o.id != id);
            return self.message = error;
        }
        self.message = format!("Material guardado: {}", &*new.name);
        self.write_mine();
    }

    pub(super) fn drop_material(&mut self, which: u32) {
        let Some(id) = self.keep.mine.objects.get(which as usize).map(|o| o.id) else { return };
        self.keep.mine.objects.retain(|o| o.id != id);
        self.message = "Material quitado de la biblioteca".into();
        self.write_mine();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{demo_scene, new_scene};
    use edilpir_math::vec3;

    fn folder(name: &str) -> PathBuf {
        let folder = std::env::temp_dir().join(format!("edilpir-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        folder
    }

    #[test]
    fn objects_go_from_one_window_to_another() {
        let folder = folder("copiar");
        let [mut a, mut b] = [new_scene(), demo_scene()].map(|scene| {
            let mut e = Editor::new(scene);
            e.keep_in(folder.clone(), super::super::start::EVERY);
            e
        });
        a.paste();
        assert_eq!(a.document.scene.objects.len(), 0);
        let ids: Vec<ObjectId> = ["Padre", "Hijo"].iter().map(|n| a.document.scene.add(n, Arc::new(cube(1.0)), false).id).collect();
        a.document.scene.set_parent(ids[1], Some(ids[0]));
        a.document.select(Some(ids[0]));
        assert!(a.copy(), "con el padre va el hijo");
        let before = b.document.scene.objects.len();
        b.paste();
        assert_eq!(b.document.scene.objects.len(), before + 2);
        assert_eq!(b.document.selected().len(), 1);
        let [father, son] = [0, 1].map(|i| &b.document.scene.objects[before + i]);
        assert_eq!(son.parent(), Some(father.id));
        assert!(b.document.undo() && b.document.scene.objects.len() == before);
        // Cortar en la otra ventana y pegar en esta.
        let ring = b.document.scene.objects[1].id;
        b.document.select(Some(ring));
        b.cut_out();
        assert!(b.document.scene.get(ring).is_none());
        a.paste();
        assert_eq!(a.document.scene.objects.len(), 3);
        assert_eq!(a.document.scene.objects[2].transform.position, vec3(0.0, 0.42, 0.0));
        a.leave();
        b.leave();
        std::fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn materials_are_kept_for_other_projects() {
        let folder = folder("mios");
        let mut e = Editor::new(demo_scene());
        e.keep_in(folder.clone(), super::super::start::EVERY);
        e.keep_material();
        assert!(e.my_materials().is_empty(), "sin nada elegido no se guarda nada");
        for i in [1, 2, 1] {
            let id = e.document.scene.objects[i].id;
            e.document.select(Some(id));
            e.keep_material();
        }
        assert_eq!(e.my_materials().len(), 2, "el mismo no se guarda dos veces");
        let mut other = Editor::new(new_scene());
        other.keep_in(folder.clone(), super::super::start::EVERY);
        let mine = other.my_materials();
        assert_eq!(mine[0].0, "Toro");
        assert!(mine[0].1.is(&Stuff::of(&e.document.scene.objects[1])));
        other.drop_material(0);
        assert_eq!(e.my_materials().len(), 1, "la otra ventana se entera");
        e.leave();
        other.leave();
        std::fs::remove_dir_all(folder).unwrap();
    }
}
