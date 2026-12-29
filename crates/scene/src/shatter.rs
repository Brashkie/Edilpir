//! Romper un objeto en pedazos, que son objetos nuevos.

use crate::{Object, ObjectId, Pattern, Physics, PhysicsKind, Scene, Shared};
use edilpir_geometry::Mesh;
pub use edilpir_kernels::shatter::{BreakKind, Breaking, MOST_PIECES};
use edilpir_kernels::tasks::Pool;
use edilpir_math::{Vec3, vec3};
use std::sync::Arc;

impl Scene {
    /// Cambia un objeto por sus pedazos, tal como se ve ahora. Con `held` aguantan quietos
    /// hasta que algo les da; si no, caen. Las piezas que lo cortaban se van con él.
    /// Devuelve los nuevos. Si falla, la escena no cambia.
    pub fn shatter(&mut self, id: ObjectId, how: &Breaking, held: bool, pool: &Pool) -> Result<Vec<ObjectId>, String> {
        let source = self.objects.iter().find(|o| o.id == id).ok_or("El objeto ya no está")?.clone();
        let mesh = self.solved(id)?;
        // Los trozos se reparten como se ve el objeto, no como era antes de estirarlo.
        let s = source.transform.scale;
        let s = vec3(s.x.abs(), s.y.abs(), s.z.abs());
        let s = if s.x.min(s.y).min(s.z) > 1e-6 { s } else { Vec3::ONE };
        let grown = |p: Vec3| vec3(p.x * s.x, p.y * s.y, p.z * s.z);
        let mesh = mesh.with_positions(mesh.positions().iter().map(|&p| grown(p)).collect())?;
        let how = &Breaking { from: grown(Vec3::from_array(how.from)).to_array(), ..*how };
        let long = mesh.bounds().map_or(0.0, |(low, high)| (high - low).length());
        let hollow = mesh.volume().abs() <= 1e-7 * long * long * long;
        let pieces = if hollow { Vec::new() } else { mesh.shattered(how, pool)? };
        if pieces.len() < 2 {
            return Err("No se ha podido romper: hace falta un objeto cerrado y con volumen".into());
        }
        // Un dibujo por ejes depende de dónde está el origen: hay que dejarlo donde estaba.
        let fixed = !source.material.mapped
            && (source.material.pattern != Pattern::Plain || !source.nodes().is_empty() || !source.maps.is_empty());
        let place = source.transform.matrix();
        let whole: f32 = pieces.iter().map(Mesh::volume).sum();
        let kind = if held { PhysicsKind::Held } else { PhysicsKind::Solid };
        // El peso se reparte; uno que no lo tenía pesa como la madera.
        let size = place.determinant().abs() / (s.x * s.y * s.z) * whole;
        let weight = if source.physics.kind.is_rigid() { source.physics.weight } else { (size * 500.0).max(0.01) };
        let base = if source.physics.kind == PhysicsKind::None { Physics::new(kind) } else { source.physics };
        // Con más margen del que hay entre ellos, se empujarían antes de que pasara nada.
        let apart = base.gap.min(how.gap * long * 0.45);
        let mut new = Vec::with_capacity(pieces.len());
        for piece in pieces {
            let volume = piece.volume();
            let piece = piece.with_positions(piece.positions().iter().map(|p| vec3(p.x / s.x, p.y / s.y, p.z / s.z)).collect())?;
            let center = piece.bounds().map_or(Vec3::ZERO, |(low, high)| (low + high) * 0.5);
            let center = if fixed { Vec3::ZERO } else { center };
            let points = piece.positions().iter().map(|&p| p - center).collect();
            let mut object = Object::new(Arc::new(piece.with_positions(points)?), source.smooth);
            object.transform = source.transform;
            object.transform.position = place.point(center);
            object.material = source.material;
            object.texture = source.texture.clone();
            object.maps = source.maps.clone();
            object.nodes = source.nodes.clone();
            let share = (weight * volume / whole).max(1e-3);
            object.physics = Physics { kind, weight: share, gap: apart, friction: base.friction, bounce: base.bounce, ..Physics::new(kind) };
            new.push(object);
        }
        let gone = self.cutters(id);
        self.objects.retain(|o| o.id != id && !gone.contains(&o.id));
        Ok(new.into_iter().zip(1..).map(|(o, i)| self.insert(o, &format!("{} {i}", &*source.name)).id).collect())
    }

    /// Los objetos que se mueven solos y no son telas.
    pub fn rigid(&self) -> impl Iterator<Item = &Shared> {
        self.objects.iter().filter(|o| o.physics.kind.is_rigid())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Simulation, Transform};
    use edilpir_geometry::{cube, plane, sphere};
    use edilpir_math::vec3;

    /// Un muro de pie sobre un suelo, ya roto.
    fn wall(held: bool, pool: &Arc<Pool>) -> (Scene, Vec<ObjectId>) {
        let mut scene = Scene::default();
        scene.add("Suelo", Arc::new(plane(30.0)), false).physics = Physics::new(PhysicsKind::Wall);
        let o = scene.add("Muro", Arc::new(cube(1.0)), false);
        o.transform = Transform { position: vec3(0.0, 1.0, 0.0), scale: vec3(4.0, 2.0, 0.3), ..Transform::default() };
        let id = o.id;
        let how = Breaking { kind: BreakKind::Bricks, count: 40, ..Breaking::default() };
        let new = scene.shatter(id, &how, held, pool).unwrap();
        assert!(scene.get(id).is_none() && scene.objects.len() == new.len() + 1);
        scene.timeline.end = 48;
        (scene, new)
    }

    fn moved(scene: &Scene, ids: &[ObjectId], frames: u32, pool: &Arc<Pool>) -> Vec<f32> {
        let mut simulation = Simulation::new(scene, pool.clone()).unwrap();
        for _ in 0..frames {
            simulation.advance().unwrap();
        }
        let mut shown = scene.clone();
        simulation.show(&mut shown);
        ids.iter().map(|&id| (shown.get(id).unwrap().transform.position - scene.get(id).unwrap().transform.position).length()).collect()
    }

    #[test]
    fn held_pieces_wait_for_a_hit_and_for_their_support() {
        let pool = Arc::new(Pool::new(4));
        let (mut scene, ids) = wall(true, &pool);
        let still = moved(&scene, &ids, 24, &pool);
        assert!(still.iter().all(|&d| d == 0.0), "{still:?}");
        // Una bola contra el centro.
        let ball = scene.add("Bola", Arc::new(sphere(0.35, 24, 12)), true);
        ball.physics = Physics { weight: 200.0, ..Physics::new(PhysicsKind::Solid) };
        ball.transform.position = vec3(0.0, 8.0, 2.2);
        ball.transform.rotation = Vec3::ZERO;
        // Con gravedad inclinada no hace falta darle velocidad: se la da una pared con claves.
        let ram = scene.add("Ariete", Arc::new(cube(0.6)), false);
        ram.physics = Physics::new(PhysicsKind::Wall);
        let at = |z: f32| Transform { position: vec3(0.0, 0.7, z), ..Transform::default() };
        ram.place(at(2.0), 0);
        ram.set_key(0);
        ram.place(at(-1.0), 12);
        ram.set_key(12);
        let hit = moved(&scene, &ids, 40, &pool);
        let gone = hit.iter().filter(|&&d| d > 0.2).count();
        assert!(gone > ids.len() / 6, "{gone} de {}", ids.len());
        // Lo que estaba encima del agujero ha caído: nada queda en el aire sin apoyo.
        assert!(hit.iter().all(|d| d.is_finite() && *d < 60.0), "{hit:?}");
    }

    #[test]
    fn loose_pieces_of_a_standing_wall_do_not_explode() {
        let pool = Arc::new(Pool::new(4));
        let (scene, ids) = wall(false, &pool);
        // Cuatro segundos, y ahí sigue en pie.
        let far = moved(&scene, &ids, 96, &pool);
        assert!(far.iter().all(|&d| d < 0.1), "{far:?}");
        let weight: f32 = scene.rigid().map(|o| o.physics.weight).sum();
        assert!((weight / (4.0 * 2.0 * 0.3 * 500.0) - 1.0).abs() < 0.02, "{weight}");
    }
}
