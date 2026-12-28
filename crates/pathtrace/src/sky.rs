//! Luz del cielo calculada a partir de la composición de la atmósfera.
//!
//! El aire dispersa sobre todo el azul (Rayleigh); las partículas, todos los
//! colores y hacia delante (Mie); el ozono absorbe el verde y el rojo. La luz que
//! rebota varias veces se resume en una tabla, como propone Hillaire (2020).

use edilpir_kernels::SKY_SIZE;
use edilpir_kernels::tasks::Pool;
use std::f32::consts::PI;

type Rgb = [f32; 3];

/// Radios de la Tierra y del final de la atmósfera, en kilómetros.
const GROUND: f32 = 6360.0;
const TOP: f32 = 6460.0;
/// Altura desde la que se mira.
const EYE: f32 = 0.2;
/// Por kilómetro, a nivel del mar.
const RAYLEIGH: Rgb = [5.802e-3, 13.558e-3, 33.1e-3];
const MIE: f32 = 3.996e-3;
const MIE_ABSORBED: f32 = 4.4e-4;
const OZONE: Rgb = [0.65e-3, 1.881e-3, 0.085e-3];
/// Luz que devuelve el suelo.
const ALBEDO: f32 = 0.3;
/// Preferencia de las partículas por dispersar hacia delante.
const FORWARD: f32 = 0.8;

pub struct Air {
    /// Altura del sol y bruma con las que se calculó.
    pub key: (f32, f32),
    /// Filas de abajo arriba, con el sol a la izquierda. El núcleo describe el reparto.
    pub colors: Vec<Rgb>,
    /// Parte de la luz del sol que llega al suelo.
    pub sun: Rgb,
    model: Model,
}

fn map(f: impl Fn(usize) -> f32) -> Rgb {
    [f(0), f(1), f(2)]
}

/// Lo que dispersan el aire y las partículas a una altura, y lo que se pierde.
fn medium(height: f32, haze: f32) -> (Rgb, f32, Rgb) {
    let height = height.max(0.0);
    let air = (-height / 8.0).exp();
    let dust = (-height / 1.2).exp() * haze;
    let ozone = (1.0 - (height - 25.0).abs() / 15.0).max(0.0);
    let rayleigh = RAYLEIGH.map(|c| c * air);
    let mie = MIE * dust;
    (rayleigh, mie, map(|i| rayleigh[i] + mie + MIE_ABSORBED * dust + OZONE[i] * ozone))
}

/// Distancia a una esfera centrada en la Tierra desde dentro de ella.
fn exit(radius: f32, up: f32, sphere: f32) -> f32 {
    let half = radius * up;
    -half + (half * half - radius * radius + sphere * sphere).max(0.0).sqrt()
}

/// Distancia al suelo, si el rayo baja hasta él.
fn ground(radius: f32, up: f32) -> Option<f32> {
    let half = radius * up;
    let inside = half * half - radius * radius + GROUND * GROUND;
    (up < 0.0 && inside >= 0.0).then(|| -half - inside.sqrt())
}

/// Tabla de dos entradas entre 0 y 1, con interpolación.
struct Table<const N: usize>(Vec<Rgb>);

impl<const N: usize> Table<N> {
    fn new(f: impl Fn(f32, f32) -> Rgb) -> Table<N> {
        let at = |i: usize| i as f32 / (N - 1) as f32;
        Table((0..N * N).map(|i| f(at(i % N), at(i / N))).collect())
    }

    fn get(&self, x: f32, y: f32) -> Rgb {
        let (x, y) = (x.clamp(0.0, 1.0) * (N - 1) as f32, y.clamp(0.0, 1.0) * (N - 1) as f32);
        let (i, j) = ((x as usize).min(N - 2), (y as usize).min(N - 2));
        let (fx, fy) = (x - i as f32, y - j as f32);
        let p = |i: usize, j: usize, c: usize| self.0[j * N + i][c];
        map(|c| {
            let low = p(i, j, c) * (1.0 - fx) + p(i + 1, j, c) * fx;
            let high = p(i, j + 1, c) * (1.0 - fx) + p(i + 1, j + 1, c) * fx;
            low * (1.0 - fy) + high * fy
        })
    }
}

/// La altura se reparte con más detalle cerca del suelo.
fn height_of(y: f32) -> f32 {
    y * y * (TOP - GROUND)
}

struct Model {
    haze: f32,
    /// Luz del sol que llega, por coseno del sol con la vertical y altura.
    arriving: Table<64>,
    /// Luz de los rebotes a partir del segundo.
    ambient: Table<24>,
}

impl Model {
    fn new(haze: f32) -> Model {
        let arriving = Table::new(|x, y| {
            let (radius, up) = (GROUND + height_of(y), x * 2.0 - 1.0);
            if ground(radius, up).is_some() {
                return [0.0; 3];
            }
            const STEPS: usize = 48;
            let length = exit(radius, up, TOP);
            let mut depth = [0.0; 3];
            for i in 0..STEPS {
                // Pasos cortos al principio, donde el aire es más denso.
                let (a, b) = (i as f32 / STEPS as f32, (i + 1) as f32 / STEPS as f32);
                let (t, step) = ((a * a + b * b) * 0.5 * length, (b * b - a * a) * length);
                let height = (radius * radius + t * t + 2.0 * radius * t * up).sqrt() - GROUND;
                let lost = medium(height, haze).2;
                depth = map(|c| depth[c] + lost[c] * step);
            }
            depth.map(|d| (-d).exp())
        });
        let mut model = Model { haze, arriving, ambient: Table(vec![[0.0; 3]; 24 * 24]) };
        model.ambient = Table::new(|x, y| {
            let (radius, sun) = (GROUND + height_of(y).max(0.01), x * 2.0 - 1.0);
            const SIDE: usize = 8;
            let (mut light, mut again) = ([0.0; 3], [0.0; 3]);
            for i in 0..SIDE * SIDE {
                // Direcciones repartidas por igual en la esfera.
                let up = (i / SIDE) as f32 / SIDE as f32 * 2.0 - 1.0 + 1.0 / SIDE as f32;
                let turn = ((i % SIDE) as f32 + 0.5) / SIDE as f32 * PI;
                let aligned = up * sun + ((1.0 - up * up) * (1.0 - sun * sun)).sqrt() * turn.cos();
                let (l, a) = model.gather(radius, up, sun, aligned, None);
                light = map(|c| light[c] + l[c] / (SIDE * SIDE) as f32);
                again = map(|c| again[c] + a[c] / (SIDE * SIDE) as f32);
            }
            // Suma de la serie infinita de rebotes.
            map(|c| light[c] / (1.0 - again[c].min(0.99)))
        });
        model
    }

    /// Luz que llega por un rayo, para un sol de intensidad 1. `up` y `sun` son
    /// los cosenos del rayo y del sol con la vertical, y `aligned`, el de ambos.
    /// `ambient` añade los rebotes; sin ella se supone dispersión uniforme y se
    /// devuelve además qué parte volvería a dispersarse.
    fn gather(&self, radius: f32, up: f32, sun: f32, aligned: f32, ambient: Option<&Table<24>>) -> (Rgb, Rgb) {
        let floor = ground(radius, up);
        let length = floor.unwrap_or_else(|| exit(radius, up, TOP));
        let steps = if ambient.is_some() { 40 } else { 20 };
        let uniform = 1.0 / (4.0 * PI);
        let (air_phase, dust_phase) = if ambient.is_some() {
            let g = FORWARD;
            let dust = (1.0 - g * g) / (1.0 + g * g - 2.0 * g * aligned).powf(1.5) * uniform;
            (3.0 / (16.0 * PI) * (1.0 + aligned * aligned), dust)
        } else {
            (uniform, uniform)
        };
        let (mut light, mut again, mut through) = ([0.0; 3], [0.0; 3], [1.0f32; 3]);
        // A distancia `t`: altura y coseno del sol con la vertical de ese punto.
        let place = |t: f32| {
            let r = (radius * radius + t * t + 2.0 * radius * t * up).sqrt();
            (r - GROUND, (radius * sun + t * aligned) / r)
        };
        let tables = |height: f32, sun: f32| {
            (sun * 0.5 + 0.5, (height.max(0.0) / (TOP - GROUND)).sqrt())
        };
        for i in 0..steps {
            let (a, b) = (i as f32 / steps as f32, (i + 1) as f32 / steps as f32);
            let (t, step) = ((a * a + b * b) * 0.5 * length, (b * b - a * a) * length);
            let (height, sun) = place(t);
            let (rayleigh, mie, lost) = medium(height, self.haze);
            let (x, y) = tables(height, sun);
            let direct = self.arriving.get(x, y);
            let extra = ambient.map_or([0.0; 3], |table| table.get(x, y));
            for c in 0..3 {
                let scattered = rayleigh[c] + mie;
                let source = direct[c] * (rayleigh[c] * air_phase + mie * dust_phase) + scattered * extra[c];
                let kept = (-lost[c] * step).exp();
                // Integral exacta del tramo si el medio no cambia en él.
                let share = through[c] * (1.0 - kept) / lost[c].max(1e-12);
                light[c] += source * share;
                again[c] += scattered * share;
                through[c] *= kept;
            }
        }
        if let Some(t) = floor {
            let (height, sun) = place(t);
            let (x, y) = tables(height, sun);
            let direct = self.arriving.get(x, y);
            light = map(|c| light[c] + through[c] * direct[c] * sun.max(0.0) * ALBEDO / PI);
        }
        (light, again)
    }
}

impl Air {
    /// `last` ahorra buena parte del cálculo si tiene la misma bruma.
    pub fn new(elevation: f32, haze: f32, last: Option<Air>, pool: &Pool) -> Air {
        let model = match last {
            Some(air) if air.key.1 == haze => air.model,
            _ => Model::new(haze.clamp(0.0, 20.0)),
        };
        let (sun, flat) = elevation.clamp(-0.1, PI / 2.0).sin_cos();
        let radius = GROUND + EYE;
        let last = (SKY_SIZE - 1) as f32;
        let mut colors = vec![[0.0; 3]; SKY_SIZE * SKY_SIZE];
        let mut rows: Vec<&mut [Rgb]> = colors.chunks_mut(SKY_SIZE).collect();
        pool.for_each_mut(&mut rows, |y, row| {
            for (x, color) in row.iter_mut().enumerate() {
                let half_turn = x as f32 / last;
                let up = (y as f32 / last).powi(2);
                let turn = 1.0 - 2.0 * half_turn * half_turn; // coseno del giro
                let aligned = up * sun + (1.0 - up * up).max(0.0).sqrt() * flat * turn;
                *color = model.gather(radius, up, sun, aligned, Some(&model.ambient)).0;
            }
        });
        let height = (EYE / (TOP - GROUND)).sqrt();
        let light = model.arriving.get(sun * 0.5 + 0.5, height);
        Air { key: (elevation, haze), colors, sun: light, model }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn air(elevation: f32, haze: f32) -> Air {
        Air::new(elevation, haze, None, &Pool::new(2))
    }

    /// Color en el cenit y en el horizonte, frente al sol.
    fn at(air: &Air) -> (Rgb, Rgb) {
        (air.colors[SKY_SIZE * (SKY_SIZE - 1)], air.colors[0])
    }

    #[test]
    fn noon_is_blue_and_sunset_is_red() {
        let noon = air(1.0, 1.0);
        let (zenith, horizon) = at(&noon);
        assert!(zenith[2] > 1.8 * zenith[0], "{zenith:?}");
        assert!(horizon[1] > zenith[1] && horizon[2] < 1.6 * horizon[0], "{horizon:?}");
        assert!(noon.sun[0] > 0.7 && noon.sun[2] > 0.5, "{:?}", noon.sun);

        let sunset = Air::new(0.03, 1.0, Some(air(1.0, 1.0)), &Pool::new(2));
        let (_, horizon) = at(&sunset);
        assert!(horizon[0] > 2.0 * horizon[2], "{horizon:?}");
        assert!(sunset.sun[0] > 4.0 * sunset.sun[2] && sunset.sun[0] < 0.6, "{:?}", sunset.sun);
        assert!(at(&sunset).0[1] < zenith[1] * 0.6);
    }

    #[test]
    fn extremes_are_finite_and_positive() {
        for elevation in [0.0, 0.3, PI / 2.0, 99.0, f32::MAX] {
            for haze in [0.0, 1.0, 10.0, -5.0, 1e30] {
                let air = air(elevation, haze);
                assert_eq!(air.colors.len(), SKY_SIZE * SKY_SIZE);
                let values = air.colors.iter().chain([&air.sun]).flatten();
                assert!(values.clone().all(|v| v.is_finite() && *v >= 0.0), "{elevation} {haze}");
                assert!(values.into_iter().any(|v| *v > 0.0));
            }
        }
    }
}
