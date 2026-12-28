//! Malla que se esculpe (`native/sculpt.zig`).

use std::ffi::c_void;
use std::marker::PhantomData;

pub const BRUSH_INFLATE: u32 = 0;
pub const BRUSH_SMOOTH: u32 = 1;
pub const BRUSH_FLATTEN: u32 = 2;
pub const BRUSH_PINCH: u32 = 3;

#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Brush {
    pub center: [f32; 3],
    pub radius: f32,
    /// Hacia dónde mira la superficie bajo el pincel, con longitud 1.
    pub normal: [f32; 3],
    /// Con signo: negativa hunde en vez de inflar.
    pub strength: f32,
    pub kind: u32,
}

/// Zona en la que se ajusta el tamaño de los triángulos.
#[derive(Clone, Copy, Debug)]
#[repr(C)]
pub struct Detail {
    pub center: [f32; 3],
    pub radius: f32,
    /// Longitud que se busca para las aristas.
    pub length: f32,
    /// Con 1 también se unen las que son mucho más cortas.
    pub join: u32,
    /// Triángulos a partir de los que ya no se añaden más.
    pub limit: usize,
}

/// UV de las tres esquinas de un triángulo.
type Corners = [[f32; 2]; 3];

#[repr(C)]
struct Shown<'a> {
    positions: *const [f32; 3],
    vertex_count: usize,
    triangles: *const [u32; 3],
    triangle_count: usize,
    uvs: *const Corners,
    owner: PhantomData<&'a Sculpture>,
}

unsafe extern "C" {
    fn edilpir_clay_create(
        positions: *const [f32; 3], vertex_count: usize, triangles: *const [u32; 3], triangle_count: usize,
        uvs: *const Corners,
    ) -> *mut c_void;
    fn edilpir_clay_destroy(clay: *mut c_void);
    fn edilpir_clay_show(clay: *const c_void, out: *mut Shown);
    fn edilpir_clay_brush(clay: *mut c_void, brush: *const Brush) -> usize;
    fn edilpir_clay_adjust(clay: *mut c_void, zone: *const Detail) -> usize;
    fn edilpir_clay_pick(
        clay: *mut c_void, origin: *const [f32; 3], direction: *const [f32; 3], distance: *mut f32,
    ) -> usize;
    fn edilpir_clay_moved(clay: *mut c_void);
    fn edilpir_clay_grab(
        clay: *mut c_void, from: *const [f32; 3], center: *const [f32; 3], radius: f32, delta: *const [f32; 3],
    );
}

/// Los pinceles mueven sus vértices; `adjust` cambia además sus triángulos.
pub struct Sculpture {
    clay: *mut c_void,
}

// SAFETY: solo se modifica con acceso exclusivo.
unsafe impl Send for Sculpture {}

/// Lista del núcleo. Las vacías pueden traer una dirección cualquiera.
///
/// # Safety
///
/// Si no está vacía, debe ser válida mientras dure `'a`.
unsafe fn list<'a, T>(start: *const T, count: usize) -> &'a [T] {
    // SAFETY: lo garantiza quien llama.
    if count == 0 { &[] } else { unsafe { std::slice::from_raw_parts(start, count) } }
}

impl Sculpture {
    /// `uvs` van por triángulo.
    pub fn new(positions: &[[f32; 3]], triangles: &[[u32; 3]], uvs: Option<&[Corners]>) -> Sculpture {
        assert!(triangles.as_flattened().iter().all(|&v| (v as usize) < positions.len()));
        assert!(triangles.len() < (u32::MAX / 8) as usize && positions.len() < (u32::MAX / 8) as usize);
        assert!(uvs.is_none_or(|uvs| uvs.len() == triangles.len()));
        let uvs = uvs.map_or(std::ptr::null(), <[Corners]>::as_ptr);
        // SAFETY: índices y longitudes comprobados.
        let clay = unsafe {
            edilpir_clay_create(positions.as_ptr(), positions.len(), triangles.as_ptr(), triangles.len(), uvs)
        };
        assert!(!clay.is_null(), "no hay memoria suficiente");
        Sculpture { clay }
    }

    fn show(&self) -> Shown<'_> {
        let mut shown = Shown {
            positions: std::ptr::null(),
            vertex_count: 0,
            triangles: std::ptr::null(),
            triangle_count: 0,
            uvs: std::ptr::null(),
            owner: PhantomData,
        };
        // SAFETY: `clay` es válido mientras exista `self`.
        unsafe { edilpir_clay_show(self.clay, &mut shown) };
        shown
    }

    pub fn positions(&self) -> &[[f32; 3]] {
        let s = self.show();
        // SAFETY: las listas no cambian mientras `self` esté prestado.
        unsafe { list(s.positions, s.vertex_count) }
    }

    pub fn triangles(&self) -> &[[u32; 3]] {
        let s = self.show();
        // SAFETY: como en `positions`.
        unsafe { list(s.triangles, s.triangle_count) }
    }

    pub fn uvs(&self) -> Option<&[Corners]> {
        let s = self.show();
        // SAFETY: como en `positions`; hay unas por triángulo.
        (!s.uvs.is_null()).then(|| unsafe { list(s.uvs, s.triangle_count) })
    }

    /// Debe haber tantas como antes.
    pub fn set_positions(&mut self, positions: &[[f32; 3]]) {
        let s = self.show();
        assert_eq!(positions.len(), s.vertex_count);
        if positions.is_empty() {
            return;
        }
        // SAFETY: miden lo mismo, y `self` está prestado en exclusiva.
        unsafe {
            std::ptr::copy(positions.as_ptr(), s.positions.cast_mut(), positions.len());
            edilpir_clay_moved(self.clay);
        }
    }

    /// Distancia, en longitudes de `direction`, y número del primer triángulo que
    /// toca el rayo.
    pub fn pick(&self, origin: [f32; 3], direction: [f32; 3]) -> Option<(f32, usize)> {
        let mut distance = 0.0;
        // SAFETY: solo cambia las cajas con las que busca, que no se ven desde
        // aquí, y `Sculpture` no se puede usar desde dos hilos a la vez.
        let found = unsafe { edilpir_clay_pick(self.clay, &origin, &direction, &mut distance) };
        (found < self.triangles().len()).then_some((distance, found))
    }

    /// Una pasada del pincel. Devuelve cuántos vértices ha alcanzado.
    pub fn brush(&mut self, brush: &Brush) -> usize {
        // SAFETY: `clay` es válido y está prestado en exclusiva.
        unsafe { edilpir_clay_brush(self.clay, brush) }
    }

    /// Parte, une y gira las aristas de una zona. Devuelve cuántos cambios ha
    /// hecho.
    pub fn adjust(&mut self, zone: &Detail) -> usize {
        // SAFETY: como en `brush`.
        unsafe { edilpir_clay_adjust(self.clay, zone) }
    }

    /// Desplaza lo que en `from` estaba cerca de `center`; sin `from`, lo que
    /// está ahora.
    pub fn grab(&mut self, from: Option<&[[f32; 3]]>, center: [f32; 3], radius: f32, delta: [f32; 3]) {
        assert!(from.is_none_or(|from| from.len() == self.positions().len()));
        let from = from.map_or(std::ptr::null(), <[_]>::as_ptr);
        // SAFETY: como en `brush`; `from` tiene un punto por vértice.
        unsafe { edilpir_clay_grab(self.clay, from, &center, radius, &delta) };
    }
}

impl Drop for Sculpture {
    fn drop(&mut self) {
        // SAFETY: lo creó `new` y nadie más lo tiene.
        unsafe { edilpir_clay_destroy(self.clay) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Cuadrícula de n x n vértices en el plano XY.
    fn grid(n: u32) -> Sculpture {
        let positions: Vec<_> = (0..n * n).map(|i| [(i % n) as f32, (i / n) as f32, 0.0]).collect();
        let triangles = (0..(n - 1) * (n - 1)).flat_map(|i| {
            let a = i / (n - 1) * n + i % (n - 1);
            [[a, a + 1, a + n], [a + 1, a + n + 1, a + n]]
        });
        Sculpture::new(&positions, &triangles.collect::<Vec<_>>(), None)
    }

    #[test]
    fn brushes_move_only_what_they_touch() {
        let brush = |kind, strength| Brush {
            center: [10.0, 10.0, 0.0], radius: 4.0, normal: [0.0, 0.0, 1.0], strength, kind,
        };
        let mut s = grid(21);
        let (t, triangle) = s.pick([10.2, 10.1, 5.0], [0.0, 0.0, -1.0]).unwrap();
        assert!((t - 5.0).abs() < 1e-5 && triangle < 800);
        assert!(s.pick([30.0, 0.0, 5.0], [0.0, 0.0, -1.0]).is_none());
        let touched = s.brush(&brush(BRUSH_INFLATE, 0.5));
        let top = s.positions()[10 * 21 + 10][2];
        assert!((top - 2.0).abs() < 1e-5 && touched == 45, "{top} {touched}");
        assert_eq!(s.positions().iter().filter(|p| p[2] != 0.0).count(), touched);
        s.brush(&brush(BRUSH_SMOOTH, 1.0));
        assert!(s.positions()[10 * 21 + 10][2] < top);
        (0..40).for_each(|_| _ = s.brush(&brush(BRUSH_FLATTEN, 1.0)));
        let near: Vec<f32> = [10 * 21 + 10, 10 * 21 + 11, 11 * 21 + 10].map(|i| s.positions()[i][2]).into();
        assert!(near.iter().all(|z| (z - near[0]).abs() < 0.05), "{near:?}");

        // Pellizcar acerca al centro y arrastrar mueve el centro justo lo pedido.
        let mut s = grid(21);
        s.brush(&brush(BRUSH_PINCH, 0.5));
        assert!(s.positions()[10 * 21 + 12][0] < 12.0 && s.positions()[10 * 21 + 12][2] == 0.0);
        let mut s = grid(21);
        let from = s.positions().to_vec();
        s.grab(Some(&from), [10.0, 10.0, 0.0], 4.0, [1.0, 2.0, 3.0]);
        assert_eq!(s.positions()[10 * 21 + 10], [11.0, 12.0, 3.0]);
        assert_eq!(s.positions()[0], [0.0; 3]);
        // Una malla vacía no da problemas.
        let mut empty = Sculpture::new(&[], &[], None);
        empty.set_positions(&[]);
        assert_eq!((empty.brush(&brush(BRUSH_INFLATE, 1.0)), empty.positions().len(), empty.triangles().len()), (0, 0, 0));
        // El borde de una lámina no se encoge al suavizar.
        let mut s = grid(21);
        s.brush(&Brush { center: [10.0, 0.0, 0.0], ..brush(BRUSH_SMOOTH, 1.0) });
        assert!(s.positions()[..21].iter().all(|p| p[1].abs() < 1e-6));
    }
}
