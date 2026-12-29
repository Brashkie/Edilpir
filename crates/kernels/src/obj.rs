//! Entrada segura a la geometría de los archivos OBJ (`native/obj.zig`).

use crate::files::{Arena, List};
use std::ffi::c_void;

type Point = [f32; 3];
type Uv = [f32; 2];

/// Caras con el mismo objeto y material, y solo los vértices que usan.
#[repr(C)]
pub struct Group<'a> {
    pub name: List<'a, u8>,
    pub material: List<'a, u8>,
    pub positions: List<'a, Point>,
    pub corners: List<'a, u32>,
    pub ends: List<'a, u32>,
    /// Por esquina, o vacío.
    pub uvs: List<'a, Uv>,
    smooth: u32,
}

impl Group<'_> {
    pub fn is_smooth(&self) -> bool {
        self.smooth != 0
    }
}

#[repr(C)]
struct Read<'a> {
    groups: List<'a, Group<'a>>,
    libraries: List<'a, u8>,
    message: List<'a, u8>,
    line: usize,
}

/// Un objeto para escribir. Las listas son las de su malla.
#[repr(C)]
pub struct Object<'a> {
    pub positions: List<'a, Point>,
    pub corners: List<'a, u32>,
    /// Vacío si todas las caras son triángulos.
    pub ends: List<'a, u32>,
    pub uvs: List<'a, Uv>,
    pub matrix: crate::geometry::Columns,
    /// Lo que va entre los vértices y las caras.
    pub middle: List<'a, u8>,
    /// Número en el archivo del primer vértice y de la primera UV.
    pub first: usize,
    pub first_uv: usize,
    /// 1 si hay que darles la vuelta a las caras.
    pub mirrored: u32,
}

unsafe extern "C" {
    fn edilpir_obj_read(text: List<u8>, name: List<u8>, out: *mut Read) -> *mut c_void;
    fn edilpir_obj_write(object: *const Object, out: *mut List<u8>) -> *mut c_void;
}

/// Lee la geometría y se la pasa a `use_it` con los nombres de los archivos de materiales.
/// Los índices ya están comprobados. `name` es el de lo que no tenga otro.
pub fn read<R>(text: &[u8], name: &str, use_it: impl FnOnce(&[Group], &[u8]) -> R) -> Result<R, String> {
    let mut out = Read { groups: List::default(), libraries: List::default(), message: List::default(), line: 0 };
    // SAFETY: lo leído dura lo que la respuesta, y `use_it` no puede quedárselo porque
    // sirve para cualquier duración.
    let _arena = Arena::new(unsafe { edilpir_obj_read(text.into(), name.as_bytes().into(), &mut out) });
    if out.message.is_empty() {
        return Ok(use_it(&out.groups, &out.libraries));
    }
    let message = String::from_utf8_lossy(&out.message);
    Err(if out.line > 0 { format!("OBJ, línea {}: {message}", out.line) } else { format!("OBJ: {message}") })
}

/// Añade a `text` los vértices, las UV, `middle` y las caras.
pub fn write(object: &Object, text: &mut Vec<u8>) {
    let corners = object.corners.len();
    assert!(object.corners.iter().all(|&v| (v as usize) < object.positions.len()));
    assert!(object.ends.windows(2).all(|e| e[0] <= e[1]) && object.ends.last().is_none_or(|&e| e as usize == corners));
    assert!(object.uvs.is_empty() || object.uvs.len() == corners);
    let mut out = List::default();
    // SAFETY: listas válidas y comprobadas; el texto dura lo que la respuesta.
    let _arena = Arena::new(unsafe { edilpir_obj_write(object, &mut out) });
    text.extend_from_slice(&out);
}
