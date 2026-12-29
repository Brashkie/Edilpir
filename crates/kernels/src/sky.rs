//! Entrada segura a la luz del cielo (`native/sky.zig`).

use crate::SKY_SIZE;
use crate::tasks::{Pool, Raw};

type Rgb = [f32; 3];

unsafe extern "C" {
    fn edilpir_sky_model() -> usize;
    fn edilpir_sky(
        model: *mut f32, known: bool, elevation: f32, haze: f32, pool: *mut Raw, colors: *mut Rgb, sun: *mut Rgb,
    );
}

pub struct Air {
    /// Altura del sol y bruma con las que se calculó.
    pub key: (f32, f32),
    /// Filas de abajo arriba, con el sol a la izquierda. El núcleo describe el reparto.
    pub colors: Vec<Rgb>,
    /// Parte de la luz del sol que llega al suelo.
    pub sun: Rgb,
    /// Tablas del núcleo; solo dependen de la bruma.
    model: Vec<f32>,
}

impl Air {
    /// `last` ahorra casi todo el cálculo si tiene la misma bruma.
    pub fn new(elevation: f32, haze: f32, last: Option<Air>, pool: &Pool) -> Air {
        let known = last.as_ref().is_some_and(|air| air.key.1 == haze);
        // SAFETY: solo devuelve un tamaño.
        let size = unsafe { edilpir_sky_model() };
        let model = last.map_or_else(|| vec![0.0; size], |air| air.model);
        let mut air = Air { key: (elevation, haze), colors: vec![[0.0; 3]; SKY_SIZE * SKY_SIZE], sun: [0.0; 3], model };
        let (model, colors) = (air.model.as_mut_ptr(), air.colors.as_mut_ptr());
        // SAFETY: las dos listas tienen el tamaño que pide el núcleo, que las rellena enteras.
        unsafe { edilpir_sky(model, known, elevation, haze, pool.raw(), colors, &mut air.sun) };
        air
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::PI;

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
