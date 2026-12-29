//! Polinomios para el seno y el coseno del remolino de las partículas. Los escribe
//! `tools/ondas.f90`; no se editan a mano.
//!
//! Con f de -1/2 a 1/2 y z = f², s = f·sine(z) y c = cosine(z), y de ahí el seno de una
//! vuelta f es s·c y su coseno, 1 - s². Del grado mayor al menor.

/// Error mayor: 8.3E-07
pub const sine = [4]f32{ -7.843740326E-01, 3.594788079E+00, -7.307443421E+00, 4.442867903E+00 };
/// Error mayor: 9.5E-06
pub const cosine = [4]f32{ -1.728348666E+00, 5.715238396E+00, -6.977642057E+00, 1.414204080E+00 };
