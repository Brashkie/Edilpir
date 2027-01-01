//! Entrada segura a las mallas y las transformaciones del núcleo
//! (`native/geometry.zig` y `native/math.zig`).
//!
//! Una operación recibe una malla y devuelve otra. Los índices los comprueba el
//! propio núcleo antes de empezar.

use std::ffi::c_void;

type Point = [f32; 3];
type Uv = [f32; 2];

/// Debe coincidir con `Op` en `geometry.zig`.
#[derive(Clone, Copy, Debug, Default)]
#[repr(u32)]
pub enum Op {
    /// Comprobar la malla, medirla y sacar los triángulos de sus caras.
    #[default]
    Finish,
    /// UV por esquina de cara; `list` son los triángulos y `values` sus UV.
    CornerUvs,
    Subdivide,
    /// `counts`: espejos X, Y y Z, niveles y copias; `numbers`: separación. Lo demás
    /// va en `list` y `values`, en el orden de `More` en `geometry.zig`.
    Modify,
    /// `counts`: forma y divisiones; `numbers`: medidas.
    Primitive,
    /// De todas las caras o, si `counts[0]` no es 0, de las de `list`.
    Edges,
    ExtrudeFaces,
    ExtrudeEdges,
    Inset,
    Bevel,
    LoopCut,
    Merge,
    Fill,
    DeleteFaces,
    /// `values`: distancia de cada vértice al plano.
    Crossings,
    /// `list`: por cruce, sus dos vértices y si se acepta; `values`: el punto.
    Cut,
    UnfoldFlat,
    /// `counts[0]`: forma de repartir.
    Unwrap,
    /// `values`: las UV de las esquinas de las caras de `list`.
    Project,
    /// Dos cuerpos seguidos en una malla. `counts`: sumar, restar o lo común, y los
    /// puntos y las caras del primero. `number`: aristas que no cierran.
    Solid,
    /// Como `Finish` sin sacar los triángulos: `number` es 1 si siguen siendo los de `list`.
    Still,
    /// `counts[0]`: los triángulos que han de quedar, más o menos.
    Reduce,
    /// `counts[0]`: cuadrados a lo largo del lado mayor.
    Remesh,
    /// `list`: `counts[0]` caras o, si es 0, aristas. `number`: la primera cara nueva.
    Bridge,
    /// `list`: las caras a las que se da la vuelta.
    Flip,
    /// Todas hacia fuera. `number`: cuántas se han girado.
    Orient,
}

pub const CUBE: u32 = 0;
pub const PLANE: u32 = 1;
pub const TORUS: u32 = 2;
pub const SPHERE: u32 = 3;
pub const CYLINDER: u32 = 4;
pub const CONE: u32 = 5;
pub const CAPSULE: u32 = 6;
pub const TUBE: u32 = 7;
pub const SPRING: u32 = 8;
pub const GEAR: u32 = 9;
pub const STAIRS: u32 = 10;
pub const TERRAIN: u32 = 11;

/// Índice que no apunta a nada.
pub const NONE: u32 = u32::MAX;

#[derive(Clone, Copy, Debug, Default)]
pub struct Input<'a> {
    pub op: Op,
    pub positions: &'a [Point],
    pub corners: &'a [u32],
    /// Final de cada cara en `corners`; vacío si todas son triángulos.
    pub ends: &'a [u32],
    /// Por esquina, o vacío.
    pub uvs: &'a [Uv],
    pub list: &'a [u32],
    pub values: &'a [f32],
    pub counts: [u32; 5],
    pub numbers: [f32; 4],
}

#[repr(C)]
struct Slice<T> {
    ptr: *const T,
    len: usize,
}

impl<T> Slice<T> {
    fn of(items: &[T]) -> Slice<T> {
        Slice { ptr: items.as_ptr(), len: items.len() }
    }

    fn get(&self) -> &[T] {
        if self.len == 0 {
            return &[];
        }
        // SAFETY: solo se llama con lo que devuelve el núcleo, que vive en la
        // arena de `Output` o es un texto constante.
        unsafe { std::slice::from_raw_parts(self.ptr, self.len) }
    }
}

#[repr(C)]
struct RawInput {
    positions: Slice<Point>,
    corners: Slice<u32>,
    ends: Slice<u32>,
    uvs: Slice<Uv>,
    list: Slice<u32>,
    values: Slice<f32>,
    op: u32,
    counts: [u32; 5],
    numbers: [f32; 4],
}

#[repr(C)]
struct RawOutput {
    positions: Slice<Point>,
    corners: Slice<u32>,
    ends: Slice<u32>,
    uvs: Slice<Uv>,
    triangles: Slice<[u32; 3]>,
    triangle_uvs: Slice<[Uv; 3]>,
    picked: Slice<u32>,
    message: Slice<u8>,
    low: Point,
    high: Point,
    number: u32,
    changed: u32,
    arena: *mut c_void,
}

unsafe extern "C" {
    fn edilpir_geometry(input: *const RawInput, output: *mut RawOutput);
    fn edilpir_release(arena: *mut c_void);
    fn edilpir_polygon_normal(positions: *const Point, count: usize, face: *const u32, sides: usize, out: *mut Point);
    fn edilpir_extent(positions: *const Point, count: usize, low: *mut Point, high: *mut Point) -> usize;
    fn edilpir_vertex_normals(
        positions: *const Point, count: usize, triangles: *const [u32; 3], triangle_count: usize, out: *mut Point,
    );
    fn edilpir_unique(keys: *const [u32; 3], count: usize, out: *mut u32, firsts: *mut u32) -> usize;
    fn edilpir_uv_plane(corners: *const [Point; 3], uvs: *const [Uv; 3], out: *mut [[f32; 4]; 2]) -> bool;
    fn edilpir_rotation(angles: *const Point, out: *mut Columns);
    fn edilpir_euler(matrix: *const Columns, out: *mut Point);
    fn edilpir_inverse(matrix: *const Columns, out: *mut Columns) -> bool;
    fn edilpir_nearest_turn(turn: *const Point, last: *const Point, out: *mut Point);
}

/// Resultado de una operación. Vive en memoria del núcleo hasta que se suelta.
pub struct Output(RawOutput);

impl Output {
    /// Si trae una malla nueva.
    pub fn changed(&self) -> bool {
        self.0.changed != 0
    }

    pub fn positions(&self) -> &[Point] {
        self.0.positions.get()
    }

    pub fn corners(&self) -> &[u32] {
        self.0.corners.get()
    }

    pub fn ends(&self) -> &[u32] {
        self.0.ends.get()
    }

    pub fn uvs(&self) -> &[Uv] {
        self.0.uvs.get()
    }

    pub fn triangles(&self) -> &[[u32; 3]] {
        self.0.triangles.get()
    }

    /// Por triángulo, las de sus esquinas; vacío si la malla no tiene.
    pub fn triangle_uvs(&self) -> &[[Uv; 3]] {
        self.0.triangle_uvs.get()
    }

    /// Aristas o cruces, según la operación.
    pub fn picked(&self) -> &[u32] {
        self.0.picked.get()
    }

    /// Caja envolvente; solo tiene sentido si hay vértices.
    pub fn bounds(&self) -> (Point, Point) {
        (self.0.low, self.0.high)
    }

    pub fn number(&self) -> Option<u32> {
        (self.0.number != NONE).then_some(self.0.number)
    }
}

impl Drop for Output {
    fn drop(&mut self) {
        if !self.0.arena.is_null() {
            // SAFETY: la creó `edilpir_geometry` y solo se suelta aquí.
            unsafe { edilpir_release(self.0.arena) };
        }
    }
}

pub fn run(input: &Input) -> Result<Output, String> {
    let raw = RawInput {
        positions: Slice::of(input.positions),
        corners: Slice::of(input.corners),
        ends: Slice::of(input.ends),
        uvs: Slice::of(input.uvs),
        list: Slice::of(input.list),
        values: Slice::of(input.values),
        op: input.op as u32,
        counts: input.counts,
        numbers: input.numbers,
    };
    let mut output = std::mem::MaybeUninit::uninit();
    // SAFETY: las listas de entrada viven durante la llamada, y el núcleo
    // comprueba sus índices y rellena siempre toda la salida.
    let output = Output(unsafe {
        edilpir_geometry(&raw, output.as_mut_ptr());
        output.assume_init()
    });
    match output.0.message.get() {
        [] => Ok(output),
        message => Err(String::from_utf8_lossy(message).into_owned()),
    }
}

/// Normal de un polígono, con longitud igual al doble de su área.
pub fn polygon_normal(positions: &[Point], face: &[u32]) -> Point {
    assert!(face.len() >= 3 && face.iter().all(|&v| (v as usize) < positions.len()));
    let mut out = [0.0; 3];
    // SAFETY: la cara tiene al menos tres lados e índices válidos.
    unsafe { edilpir_polygon_normal(positions.as_ptr(), positions.len(), face.as_ptr(), face.len(), &mut out) };
    out
}

/// Caja envolvente, `None` si no hay puntos, o el primero que no es finito.
pub fn extent(positions: &[Point]) -> Result<Option<(Point, Point)>, usize> {
    let (mut low, mut high) = ([0.0; 3], [0.0; 3]);
    // SAFETY: longitud exacta de la lista.
    let good = unsafe { edilpir_extent(positions.as_ptr(), positions.len(), &mut low, &mut high) };
    if good < positions.len() { Err(good) } else { Ok((good > 0).then_some((low, high))) }
}

/// Normales por vértice, ponderadas por el área de cada triángulo.
pub fn vertex_normals(positions: &[Point], triangles: &[[u32; 3]], out: &mut [Point]) {
    assert_eq!(out.len(), positions.len());
    // El mayor de todos se busca con vectores; parar en el primero malo, no.
    let top = triangles.as_flattened().iter().fold(0, |top, &v| top.max(v));
    assert!(triangles.is_empty() || (top as usize) < positions.len());
    // SAFETY: índices comprobados y una normal por vértice.
    unsafe {
        let (p, t) = (positions.as_ptr(), triangles.as_ptr());
        edilpir_vertex_normals(p, positions.len(), t, triangles.len(), out.as_mut_ptr());
    }
}

/// Numera claves: las iguales reciben el mismo número, por orden de aparición. Devuelve
/// el de cada una y, por número, cuál fue la primera.
pub fn unique(keys: &[[u32; 3]]) -> (Vec<u32>, Vec<u32>) {
    let count = keys.len();
    assert!(count < NONE as usize);
    let (mut out, mut firsts) = (Vec::with_capacity(count), Vec::with_capacity(count));
    // SAFETY: hay sitio para todas; el núcleo escribe un número por clave y dice cuántas
    // primeras ha puesto.
    unsafe {
        let used = edilpir_unique(keys.as_ptr(), count, out.as_mut_ptr(), firsts.as_mut_ptr());
        out.set_len(count);
        firsts.set_len(used);
    }
    (out, firsts)
}

/// U y V como función de la posición dentro de un triángulo: tres factores y un
/// término cada una. `None` si el triángulo no tiene área.
pub fn uv_plane(corners: &[Point; 3], uvs: &[Uv; 3]) -> Option<[[f32; 4]; 2]> {
    let mut out = [[0.0; 4]; 2];
    // SAFETY: tamaños fijos.
    unsafe { edilpir_uv_plane(corners, uvs, &mut out) }.then_some(out)
}

/// Columnas X, Y y Z, y traslación.
pub type Columns = [Point; 4];

/// Ángulos en radianes; gira primero en X, luego en Y y luego en Z.
pub fn rotation(angles: Point) -> Columns {
    let mut out = [[0.0; 3]; 4];
    // SAFETY: tamaños fijos, aquí y en las tres siguientes.
    unsafe { edilpir_rotation(&angles, &mut out) };
    out
}

/// Inversa de `rotation`. Supone que la parte lineal es una rotación.
pub fn euler(matrix: &Columns) -> Point {
    let mut out = [0.0; 3];
    // SAFETY: tamaños fijos.
    unsafe { edilpir_euler(matrix, &mut out) };
    out
}

pub fn inverse(matrix: &Columns) -> Option<Columns> {
    let mut out = [[0.0; 3]; 4];
    // SAFETY: tamaños fijos.
    unsafe { edilpir_inverse(matrix, &mut out) }.then_some(out)
}

/// Los ángulos del mismo giro que quedan más cerca de `last`.
pub fn nearest_turn(turn: Point, last: Point) -> Point {
    let mut out = [0.0; 3];
    // SAFETY: tamaños fijos.
    unsafe { edilpir_nearest_turn(&turn, &last, &mut out) };
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bad_input_gives_a_message_and_never_reads_outside() {
        let positions = [[0.0; 3], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0]];
        let base = Input { positions: &positions, corners: &[0, 1, 2], ends: &[3], ..Default::default() };
        assert_eq!(run(&base).unwrap().triangles(), [[0, 1, 2]]);
        let bad = [
            Input { corners: &[0, 1, 3], ..base },
            Input { ends: &[2], ..base },
            Input { ends: &[4], ..base },
            Input { ends: &[3, 3], ..base },
            Input { ends: &[u32::MAX, 3], ..base },
            Input { corners: &[0, 1], ends: &[], ..base },
            Input { uvs: &[[0.0; 2]; 2], ..base },
            Input { op: Op::CornerUvs, list: &[0, 1, 2], values: &[0.0; 5], ..base },
            Input { op: Op::Inset, list: &[1], ..base },
            Input { op: Op::ExtrudeFaces, list: &[NONE], ..base },
            Input { op: Op::Bevel, list: &[0, 7], ..base },
            Input { op: Op::Bevel, list: &[0], ..base },
            Input { op: Op::LoopCut, ..base },
            Input { op: Op::Merge, list: &[3], ..base },
            Input { op: Op::Fill, list: &[0, 1, 9], ..base },
            Input { op: Op::DeleteFaces, list: &[1], ..base },
            Input { op: Op::Crossings, values: &[0.0; 2], ..base },
            Input { op: Op::Cut, list: &[0, 5, 1], values: &[0.0; 3], ..base },
            Input { op: Op::Cut, list: &[0, 1, 1], values: &[0.0; 2], ..base },
            Input { op: Op::Project, list: &[0], values: &[0.0; 5], ..base },
            Input { op: Op::Primitive, counts: [99, 0, 0, 0, 0], ..base },
            Input { op: Op::Remesh, counts: [20, 0, 0, 0, 0], ..base },
            Input { op: Op::Reduce, uvs: &[[f32::NAN; 2]; 3], ..base },
            Input { op: Op::Bridge, ..base },
            Input { op: Op::Bridge, list: &[0, 1, 2], ..base },
            Input { op: Op::Bridge, list: &[0, 1, 1, 2, 2, 0], ..base },
            Input { op: Op::Bridge, list: &[0, 9], ..base },
            Input { op: Op::Bridge, list: &[1], counts: [1, 0, 0, 0, 0], ..base },
            Input { op: Op::Primitive, counts: [TORUS, NONE, NONE, 0, 0], ..base },
        ];
        for input in bad {
            assert!(!run(&input).err().unwrap_or_default().is_empty(), "{input:?}");
        }
        assert_eq!(extent(&[]), Ok(None));
        assert_eq!(extent(&[[0.0; 3], [f32::NAN, 0.0, 0.0]]), Err(1));
    }
}
