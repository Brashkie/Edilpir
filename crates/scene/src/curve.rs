//! Curvas: una línea que pasa por unos puntos y la malla que sale de ella.

use crate::store::{Knots, Lines};
use crate::{Motion, Object, ObjectId, Scene, Transform};
use edilpir_geometry::{Faces, Mesh};
pub use edilpir_kernels::curve::{Curve, CurveKind, Knot, Row};
use edilpir_math::Vec3;
use std::sync::Arc;

/// Claves que se ponen como mucho al recorrer una curva.
const MOST_STOPS: u32 = 240;

/// Sitio de una curva: dónde está y hacia dónde sigue.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Stop {
    pub at: Vec3,
    pub way: Vec3,
}

fn mesh(curve: &Curve, knots: &[Knot]) -> Result<Mesh, String> {
    let shape = curve.build(knots).ok_or("con esos puntos no sale ninguna forma")?;
    if shape.ends.is_empty() {
        return Err("esos puntos no encierran nada".into());
    }
    Mesh::from_mapped_faces(Vec3::list(&shape.positions), Faces::from_lists(shape.corners, shape.ends), &shape.uvs)
}

impl Scene {
    pub fn add_curve(&mut self, name: &str, curve: Curve, mut knots: Vec<Knot>) -> Result<ObjectId, String> {
        let curve = curve.clean();
        Knot::clean(&mut knots);
        let object = self.add(name, Arc::new(mesh(&curve, &knots)?), true);
        (object.curve, object.knots) = (Lines::from(&[curve][..]), Knots::from(&knots[..]));
        Ok(object.id)
    }

    /// Lleva un objeto por una curva desde el primer fotograma hasta el último, mirando
    /// hacia delante. Sustituye las claves que tuviera.
    pub fn ride(&mut self, id: ObjectId, curve: ObjectId) -> Result<(), String> {
        let end = self.timeline.end.max(1);
        let count = end.min(MOST_STOPS);
        let stops = self.get(curve).map(|o| o.stops(count as usize + 1)).unwrap_or_default();
        if stops.is_empty() {
            return Err("Eso no es una curva".into());
        }
        let Some(object) = self.get_mut(id) else { return Err("El objeto ya no está".into()) };
        let mut places = Vec::with_capacity(stops.len());
        let mut last: Option<Vec3> = None;
        for (i, stop) in (0..).zip(&stops) {
            let flat = (stop.way.x * stop.way.x + stop.way.z * stop.way.z).sqrt();
            let mut turn = last.unwrap_or(Vec3::ZERO);
            if flat > 1e-4 * stop.way.length() {
                turn.y = stop.way.x.atan2(stop.way.z);
            }
            turn.x = -stop.way.y.atan2(flat);
            // Sin dar la vuelta entera al pasar de un lado al otro.
            if let Some(last) = last {
                turn.y += ((last.y - turn.y) / std::f32::consts::TAU).round() * std::f32::consts::TAU;
            }
            last = Some(turn);
            let place = Transform { position: stop.at, rotation: turn, scale: object.transform.scale };
            let frame = i * end / count;
            places.push((frame, place));
        }
        // Una a una, porque las de un hijo se cuentan desde su padre.
        let now = object.transform;
        object.motion = Motion::default();
        for (frame, place) in places {
            object.transform = place;
            object.set_key(frame);
            object.motion.set_ease(frame, crate::Ease::Linear);
        }
        object.transform = now;
        Ok(())
    }
}

impl Object {
    /// Cómo es su curva y por dónde pasa, si lo es y no se ha modelado a mano.
    pub fn curve(&self) -> Option<(&Curve, &[Knot])> {
        self.curve.first().map(|c| (c, &self.knots[..]))
    }

    /// Cambia una curva. Si falla, el objeto no cambia.
    pub fn set_curve(&mut self, curve: Curve, mut knots: Vec<Knot>) -> Result<(), String> {
        let curve = curve.clean();
        Knot::clean(&mut knots);
        self.set_base(Arc::new(mesh(&curve, &knots)?))?;
        (self.curve, self.knots) = (Lines::from(&[curve][..]), Knots::from(&knots[..]));
        Ok(())
    }

    /// La línea en tramos rectos, en los ejes del objeto.
    pub fn trail(&self) -> Vec<Row> {
        self.curve().map(|(c, knots)| c.trail(knots)).unwrap_or_default()
    }

    /// Sitios de la curva en el mundo, igual de separados. Una cerrada acaba donde empieza.
    pub fn stops(&self, count: usize) -> Vec<Stop> {
        if count < 2 {
            return Vec::new();
        }
        self.along(count, |i, _| i as f32 / (count - 1) as f32)
    }

    /// Sitios de la curva en el mundo. `share` dice cuáles, de 0 en el principio a 1 en el
    /// final, y recibe el número y lo que mide la curva.
    pub(crate) fn along(&self, count: usize, share: impl Fn(usize, f32) -> f32) -> Vec<Stop> {
        let Some((curve, _)) = self.curve() else { return Vec::new() };
        let m = self.transform.matrix();
        let mut line: Vec<Vec3> = self.trail().iter().map(|r| m.point(Vec3::from_array(r.at))).collect();
        if curve.loops() && line.len() > 2 {
            line.push(line[0]);
        }
        let mut runs = vec![0.0];
        for pair in line.windows(2) {
            runs.push(runs[runs.len() - 1] + (pair[1] - pair[0]).length());
        }
        let Some(&total) = runs.last().filter(|&&t| t > 0.0 && t.is_finite()) else { return Vec::new() };
        (0..count)
            .map(|i| {
                let run = total * share(i, total);
                let at = runs.partition_point(|&r| r <= run).clamp(1, runs.len() - 1) - 1;
                let (a, b) = (line[at], line[at + 1]);
                let long = runs[at + 1] - runs[at];
                let share = if long > 0.0 { ((run - runs[at]) / long).clamp(0.0, 1.0) } else { 0.0 };
                Stop { at: a + (b - a) * share, way: b - a }
            })
            .collect()
    }

    /// Lo que se modela a mano o se estira ya no sale de unas letras ni de una curva.
    pub(crate) fn settle(&mut self) {
        self.letters = Default::default();
        (self.curve, self.knots) = Default::default();
    }

    /// Las mismas letras o la misma curva con otro tamaño, si crece igual por todos lados.
    pub(crate) fn grow_source(&mut self, s: Vec3) {
        let by = s.x.abs();
        if (s.y.abs() - by).abs() > by * 1e-5 || (s.z.abs() - by).abs() > by * 1e-5 {
            return self.settle();
        }
        if let Some(l) = self.letters().copied() {
            let new = crate::Letters { size: l.size * by, depth: l.depth * by, bevel: l.bevel * by, ..l };
            self.letters = crate::store::Types::from(&[new][..]);
        }
        if let Some((c, knots)) = self.curve() {
            let new = Curve { radius: c.radius * by, depth: c.depth * by, bevel: c.bevel * by, ..*c };
            let at = |k: &Knot| Knot { at: k.at.map(|x| x * by), ..*k };
            let knots: Vec<Knot> = knots.iter().map(at).collect();
            (self.curve, self.knots) = (Lines::from(&[new][..]), Knots::from(&knots[..]));
        }
    }
}

/// Punto de partida de cada clase, de alrededor de un metro.
pub fn starting(kind: CurveKind) -> (&'static str, Curve, Vec<Knot>) {
    let flat = |list: &[(f32, f32)]| list.iter().map(|&(x, y)| Knot::new(x, y, 0.0)).collect::<Vec<_>>();
    match kind {
        CurveKind::Tube => (
            "Tubo",
            Curve::default(),
            vec![Knot::new(-1.0, 0.1, 0.0), Knot::new(-0.4, 0.1, 0.6), Knot::new(0.4, 0.6, -0.4), Knot::new(1.0, 1.0, 0.0)],
        ),
        CurveKind::Ribbon => (
            "Cinta",
            Curve { kind: 1, radius: 0.25, ..Curve::default() },
            vec![Knot::new(-1.5, 0.02, 0.6), Knot::new(-0.5, 0.02, -0.4), Knot::new(0.5, 0.02, 0.4), Knot::new(1.5, 0.02, -0.6)],
        ),
        CurveKind::Lathe => {
            let mut knots = flat(&[(0.0, 0.0), (0.3, 0.0), (0.42, 0.35), (0.16, 0.75), (0.26, 1.0)]);
            (knots[0].sharp, knots[1].sharp) = (1, 1);
            ("Torno", Curve { kind: 2, sides: 48, ..Curve::default() }, knots)
        }
        CurveKind::Solid => {
            let star = (0..10).map(|i| {
                let turn = i as f32 * std::f32::consts::PI / 5.0;
                let far = if i % 2 == 0 { 0.6 } else { 0.27 };
                Knot { sharp: 1, ..Knot::new(turn.sin() * far, 0.6 + turn.cos() * far, 0.0) }
            });
            ("Perfil", Curve { kind: 3, closed: 1, depth: 0.2, bevel: 0.02, ..Curve::default() }, star.collect())
        }
    }
}

/// Punto a medio camino de dos, o más allá del último si no hay otro.
pub fn between(curve: &Curve, knots: &[Knot], after: usize) -> Option<Knot> {
    let a = *knots.get(after)?;
    let next = if after + 1 < knots.len() { Some(after + 1) } else { curve.loops().then_some(0) };
    let Some(next) = next else {
        let b = knots.get(after.checked_sub(1)?)?;
        return Some(Knot { at: [0, 1, 2].map(|i| a.at[i] * 2.0 - b.at[i]), ..a });
    };
    let rows: Vec<Row> = curve.trail(knots).into_iter().filter(|r| r.knot == after as u32).collect();
    let middle = rows.get(rows.len() / 2).filter(|_| rows.len() > 2);
    let b = knots[next];
    let at = middle.map_or([0, 1, 2].map(|i| (a.at[i] + b.at[i]) * 0.5), |r| r.at);
    Some(Knot { at, width: (a.width + b.width) * 0.5, sharp: a.sharp & b.sharp })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{load, save};
    use edilpir_math::vec3;

    #[test]
    fn curves_are_saved_edited_and_forgotten_when_modeled() {
        let mut scene = Scene::default();
        for kind in [CurveKind::Tube, CurveKind::Ribbon, CurveKind::Lathe, CurveKind::Solid] {
            let (name, curve, knots) = starting(kind);
            let id = scene.add_curve(name, curve, knots.clone()).unwrap();
            let o = scene.get_mut(id).unwrap();
            let (faces, volume) = (o.base().face_count(), o.base().volume());
            assert!(faces > 10 && (kind == CurveKind::Lathe || volume > 0.0), "{name} {faces} {volume}");
            let new = between(&curve, &knots, 1).unwrap();
            let mut more = knots.clone();
            more.insert(2, new);
            o.set_curve(curve, more).unwrap();
            assert_eq!(o.curve().unwrap().1.len(), knots.len() + 1);
            // Si no sale nada, se queda como estaba.
            let before = o.base().clone();
            assert!(o.set_curve(curve, vec![knots[0]; 3]).is_err() && Arc::ptr_eq(o.base(), &before));
        }
        let path = std::env::temp_dir().join(format!("edilpir-curva-{}.edil", std::process::id()));
        save(&scene, &path).unwrap();
        let back = load(&path);
        std::fs::remove_file(&path).unwrap();
        let back = back.unwrap();
        assert!(back.objects.iter().zip(&scene.objects).all(|(a, b)| a.curve() == b.curve() && a.curve().is_some()));
        // Con la escala aplicada se ve igual y sigue siendo una curva; estirada, ya no.
        let id = scene.objects[0].id;
        let o = scene.get_mut(id).unwrap();
        o.transform.scale = vec3(2.0, 2.0, 2.0);
        let whole = o.base().volume() * 8.0;
        o.apply_scale().unwrap();
        let (curve, knots) = o.curve().map(|(c, k)| (*c, k.to_vec())).unwrap();
        o.set_curve(curve, knots).unwrap();
        assert!((o.base().volume() / whole - 1.0).abs() < 1e-3);
        o.transform.scale = vec3(2.0, 1.0, 1.0);
        o.apply_scale().unwrap();
        assert!(o.curve().is_none());
    }

    #[test]
    fn objects_ride_along_a_curve() {
        let mut scene = Scene::default();
        let square = [(0.0, 0.0), (4.0, 0.0), (4.0, 4.0), (0.0, 4.0)];
        let knots = square.map(|(x, z)| Knot { sharp: 1, ..Knot::new(x, 1.0, z) }).to_vec();
        let path = scene.add_curve("Camino", Curve { closed: 1, ..Curve::default() }, knots).unwrap();
        let car = scene.add("Coche", Arc::new(edilpir_geometry::cube(1.0)), false).id;
        scene.timeline.end = 80;
        scene.ride(car, path).unwrap();
        let at = |frame: f32| {
            let mut s = scene.clone();
            s.pose(frame);
            s.get(car).unwrap().transform
        };
        // Un lado cada veinte fotogramas, mirando hacia donde va.
        for (frame, x, z, turn) in [(10.0, 2.0, 0.0, 90.0), (30.0, 4.0, 2.0, 0.0), (50.0, 2.0, 4.0, -90.0), (70.0, 0.0, 2.0, 180.0f32)] {
            let t = at(frame);
            assert!((t.position - vec3(x, 1.0, z)).length() < 1e-3, "{frame} {:?}", t.position);
            let off = (t.rotation.y.to_degrees() - turn).rem_euclid(360.0);
            assert!(off.min(360.0 - off) < 0.1, "{frame} {}", t.rotation.y.to_degrees());
        }
        assert!((at(80.0).position - at(0.0).position).length() < 1e-3);
        assert!(scene.ride(path, car).is_err());
    }
}
