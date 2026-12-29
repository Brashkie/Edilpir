//! Entrada segura a las copias de un objeto (`native/clones.zig` y `native/crowd.zig`).

type Point = [f32; 3];

/// Más copias de un objeto no se pueden pedir.
pub const MOST: u32 = 20_000;
const NONE: u32 = u32::MAX;

/// Cómo se repite un objeto. Los valores imposibles se cambian por el más cercano que se
/// puede calcular. Lo que significa cada uno está en `native/clones.zig`.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Clones {
    /// Reja, corona, espiral, sobre otro objeto o a lo largo de una curva.
    pub way: u32,
    pub counts: [u32; 3],
    /// Se leen con `ground()` y `field()`.
    pub onto: u32,
    pub field: u32,
    pub seed: u32,
    /// El color del original, de la primera a la última, al azar o según el campo.
    pub tint: u32,
    pub gap: [f32; 3],
    pub radius: f32,
    pub laps: f32,
    pub turn: [f32; 3],
    pub grow: f32,
    pub shake: [f32; 3],
    pub spin: f32,
    pub vary: f32,
    pub wave: f32,
    pub long: f32,
    pub pace: f32,
    pub swell: f32,
    pub from: f32,
    pub to: f32,
    pub reach: f32,
    pub push: f32,
    pub size: f32,
    pub twist: f32,
    pub start: [f32; 3],
    pub end: [f32; 3],
}

impl Default for Clones {
    fn default() -> Self {
        Clones {
            way: 0,
            counts: [5, 1, 5],
            onto: NONE,
            field: NONE,
            seed: 1,
            tint: 0,
            gap: [1.5; 3],
            radius: 3.0,
            laps: 3.0,
            turn: [0.0; 3],
            grow: 1.0,
            shake: [0.0; 3],
            spin: 0.0,
            vary: 0.0,
            wave: 0.0,
            long: 4.0,
            pace: 0.5,
            swell: 0.0,
            from: 0.0,
            to: 0.0,
            reach: 2.0,
            push: 0.0,
            size: 1.0,
            twist: 0.0,
            start: [0.02, 0.15, 0.8],
            end: [1.0, 0.25, 0.02],
        }
    }
}

impl Clones {
    pub const GRID: u32 = 0;
    pub const RING: u32 = 1;
    pub const SPIRAL: u32 = 2;
    pub const SURFACE: u32 = 3;
    /// `laps` es entonces lo que avanzan, en metros por segundo.
    pub const ALONG: u32 = 4;

    pub fn clean(mut self) -> Clones {
        // SAFETY: solo cambia estos valores.
        unsafe { edilpir_clones_clean(&mut self) };
        self
    }

    pub fn total(&self) -> usize {
        // SAFETY: solo los lee.
        unsafe { edilpir_clones_total(self) as usize }
    }

    /// Número del objeto o la curva sobre los que se reparten, si es así.
    pub fn ground(&self) -> Option<u32> {
        (self.way >= Self::SURFACE && self.onto != NONE).then_some(self.onto)
    }

    /// Número del objeto que hace de campo.
    pub fn field(&self) -> Option<u32> {
        (self.field != NONE).then_some(self.field)
    }

    pub fn is_tinted(&self) -> bool {
        self.tint != 0
    }

    /// Si cambian con el fotograma aunque nada se mueva.
    pub fn is_alive(&self) -> bool {
        self.from != self.to || self.way == Self::ALONG && self.laps != 0.0 || self.pace != 0.0 && (self.wave != 0.0 || self.swell != 0.0)
    }
}

/// Una copia: posición, giro y escala, y su color.
#[derive(Clone, Copy, Debug, PartialEq)]
#[repr(C)]
pub struct Copy {
    pub place: [f32; 9],
    pub color: Point,
}

/// Malla sobre la que se reparten y de sus ejes al mundo. A lo largo de una curva, `points`
/// lleva por cada copia dónde está y hacia dónde sigue, en el mundo.
#[derive(Clone, Copy)]
pub struct Ground<'a> {
    pub points: &'a [Point],
    pub triangles: &'a [[u32; 3]],
    pub place: [Point; 4],
}

#[repr(C)]
struct Stage {
    body: [f32; 9],
    now: f32,
    fps: f32,
    has_field: bool,
    field: Point,
    points: *const Point,
    triangles: *const [u32; 3],
    triangle_count: usize,
    ground: [Point; 4],
}

unsafe extern "C" {
    fn edilpir_clones_clean(clones: *mut Clones);
    fn edilpir_clones_total(clones: *const Clones) -> u32;
    fn edilpir_clones_place(clones: *const Clones, stage: *const Stage, sums: *mut f32, out: *mut Copy) -> usize;
}

/// Todas las copias de un objeto que está en `body`, en un fotograma. Ninguna si hace falta
/// `ground` y no lo hay.
pub fn place(clones: &Clones, body: [f32; 9], (now, fps): (f32, f32), field: Option<Point>, ground: Option<Ground>) -> Vec<Copy> {
    let room = ground.map_or(0, |g| g.points.len());
    if ground.is_none() && clones.way == Clones::SURFACE || clones.way == Clones::ALONG && room < clones.total() * 2 {
        return Vec::new();
    }
    let ground = ground.unwrap_or(Ground { points: &[], triangles: &[], place: [[0.0; 3]; 4] });
    assert!(ground.triangles.iter().flatten().all(|&v| (v as usize) < ground.points.len()));
    let stage = Stage {
        body,
        now,
        fps: fps.max(1.0),
        has_field: field.is_some(),
        field: field.unwrap_or_default(),
        points: ground.points.as_ptr(),
        triangles: ground.triangles.as_ptr(),
        triangle_count: ground.triangles.len(),
        ground: ground.place,
    };
    let mut sums = vec![0.0; ground.triangles.len()];
    let mut out = vec![Copy { place: [0.0; 9], color: [0.0; 3] }; clones.total()];
    // SAFETY: hay sitio para todas las copias y para un número por triángulo, los índices
    // están comprobados y hay dos puntos por copia si van por una curva.
    let count = unsafe { edilpir_clones_place(clones, &stage, sums.as_mut_ptr(), out.as_mut_ptr()) };
    out.truncate(count);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const STILL: [f32; 9] = [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0];

    fn all(c: Clones) -> Vec<Copy> {
        place(&c, STILL, (0.0, 24.0), None, None)
    }

    #[test]
    fn they_line_up_and_follow_their_steps() {
        let grid = all(Clones { counts: [3, 2, 1], gap: [2.0, 5.0, 1.0], grow: 3.0, ..Clones::default() });
        assert_eq!(grid.len(), 6);
        assert_eq!((&grid[0].place[..3], &grid[5].place[..3]), (&[-2.0, 0.0, 0.0][..], &[2.0, 5.0, 0.0][..]));
        assert!(grid[0].place[8] == 1.0 && (grid[5].place[8] - 3.0).abs() < 1e-5);
        let ring = all(Clones { way: Clones::RING, counts: [8, 1, 1], radius: 2.0, ..Clones::default() });
        assert!(ring.iter().all(|c| (c.place[0].hypot(c.place[2]) - 2.0).abs() < 1e-5));
        // El original manda en todas.
        let mut body = STILL;
        (body[0], body[6]) = (10.0, 2.0);
        let moved = place(&Clones { counts: [3, 1, 1], ..Clones::default() }, body, (0.0, 24.0), None, None);
        assert_eq!((moved[0].place[0], moved[1].place[0], moved[1].place[6]), (7.0, 10.0, 2.0));
    }

    #[test]
    fn waves_entries_and_fields_change_them() {
        let wave = Clones { counts: [1; 3], wave: 1.0, pace: 1.0, ..Clones::default() };
        let at = |c: &Clones, frame| place(c, STILL, (frame, 24.0), Some([0.5, 0.0, 0.0]), None);
        assert!(at(&wave, 0.0)[0].place[1].abs() < 1e-5 && (at(&wave, 6.0)[0].place[1] + 1.0).abs() < 1e-4);
        let entry = Clones { counts: [3, 1, 1], from: 0.0, to: 100.0, ..Clones::default() };
        let sizes = |frame| at(&entry, frame).iter().map(|c| c.place[6]).collect::<Vec<_>>();
        assert!(entry.is_alive() && sizes(-1.0).iter().all(|s| s.abs() < 1e-5));
        assert!(sizes(60.0)[0] == 1.0 && sizes(60.0)[2].abs() < 1e-5 && sizes(200.0) == [1.0; 3]);
        let field = Clones { counts: [1; 3], push: 1.0, reach: 1000.0, size: 2.0, tint: 3, ..Clones::default() };
        let pushed = at(&field, 0.0)[0];
        assert!((pushed.place[0] + 1.0).abs() < 1e-3 && (pushed.place[6] - 2.0).abs() < 1e-3);
        assert!(pushed.color.iter().zip(field.end).all(|(a, b)| (a - b).abs() < 1e-3));
    }

    #[test]
    fn they_stand_on_a_surface_and_impossible_values_are_fixed() {
        let points = [[0.0, 0.0, 0.0], [2.0, 0.0, 0.0], [0.0, 2.0, 0.0]];
        let place_of = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0], [0.0, 0.0, 4.0]];
        let ground = Ground { points: &points, triangles: &[[0, 1, 2]], place: place_of };
        let on = Clones { way: Clones::SURFACE, counts: [500, 1, 1], gap: [0.0; 3], ..Clones::default() };
        let copies = place(&on, STILL, (0.0, 24.0), None, Some(ground));
        assert_eq!(copies.len(), 500);
        // Dentro del triángulo y con el arriba hacia su normal, que es Z.
        assert!(copies.iter().all(|c| c.place[2] == 4.0 && c.place[0] >= 0.0 && c.place[0] + c.place[1] < 2.0 + 1e-5));
        assert!(copies.iter().all(|c| (c.place[3] - std::f32::consts::FRAC_PI_2).abs() < 1e-3), "{:?}", copies[0]);
        assert!(all(on).is_empty());
        let flat = Ground { triangles: &[[0, 0, 0]], ..ground };
        assert!(place(&on, STILL, (0.0, 24.0), None, Some(flat)).is_empty());

        let bad = Clones { way: 9, counts: [u32::MAX; 3], long: 0.0, wave: f32::NAN, gap: [f32::INFINITY; 3], ..Clones::default() };
        let good = bad.clean();
        assert!(good.total() <= MOST as usize && good.total() > 10_000 && good.way == 0);
        assert!(all(bad).iter().all(|c| c.place.iter().all(|v| v.is_finite())));
        assert_eq!(Clones { counts: [20_000, 3, 1], ..bad }.clean().counts, [6666, 3, 1]);
    }
}
