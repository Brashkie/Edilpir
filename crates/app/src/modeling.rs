//! Modo edición: selección de vértices, aristas y caras de un objeto.
//!
//! Qué corresponde a qué, qué hay bajo el ratón y cómo se marca lo decide el núcleo
//! (`crates/kernels/native/select.zig`). Aquí se guarda la malla que se edita.

use crate::orbit::native;
use crate::project;
use edilpir_geometry::{Edge, EditMesh, Mesh, edge};
use edilpir_kernels::raster::Wires;
use edilpir_kernels::select::{self, Chosen, Highlight, Model, Pointer};
use edilpir_math::{Affine, Vec3};
use edilpir_raster::{Camera, Mark};
use edilpir_scene::ObjectId;
use std::cell::OnceCell;
use std::sync::Arc;

pub use edilpir_kernels::select::{Mode, Spread};

/// Por encima, cada operación dejaría de ser interactiva.
pub const MAX_FACES: usize = 1_000_000;

/// Elementos del modo en el que se está, en orden: vértices, caras, o aristas con sus
/// dos vértices.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Selection(pub(crate) Vec<u32>);

impl Selection {
    fn of(mut items: Vec<u32>) -> Selection {
        items.sort_unstable();
        items.dedup();
        Selection(items)
    }

    fn pairs(edges: impl Iterator<Item = Edge>) -> Selection {
        let mut edges: Vec<Edge> = edges.collect();
        edges.sort_unstable();
        edges.dedup();
        Selection(edges.into_flattened())
    }

    /// Las caras indicadas, expresadas en los elementos de cada modo.
    pub fn of_faces(mode: Mode, mesh: &EditMesh, faces: &[usize]) -> Selection {
        match mode {
            Mode::Vertex => Selection::of(faces.iter().flat_map(|&f| mesh.faces[f].iter().copied()).collect()),
            Mode::Edge => Selection::pairs(faces.iter().flat_map(|&f| sides(&mesh.faces[f]))),
            Mode::Face => Selection::of(faces.iter().map(|&f| f as u32).collect()),
        }
    }

    /// Las aristas indicadas; en modo cara no se pueden expresar.
    pub fn of_edges(mode: Mode, edges: &[Edge]) -> Selection {
        match mode {
            Mode::Vertex => Selection::of(edges.as_flattened().to_vec()),
            Mode::Edge => Selection::pairs(edges.iter().copied()),
            Mode::Face => Selection::default(),
        }
    }
}

pub struct EditState {
    pub id: ObjectId,
    pub mode: Mode,
    pub mesh: EditMesh,
    pub selection: Selection,
    /// Malla del documento a la que corresponde `mesh`.
    source: Arc<Mesh>,
    edges: Vec<Edge>,
    derived: Derived,
}

/// Lo que se saca de la selección y se consulta en cada fotograma. Vale mientras no
/// cambien ella ni las caras; mover los vértices no lo cambia.
#[derive(Default)]
struct Derived {
    vertices: OnceCell<Vec<u32>>,
    faces: OnceCell<Vec<usize>>,
    all_faces: OnceCell<Vec<usize>>,
    /// Por triángulo, si es de una cara elegida.
    lit: OnceCell<Vec<bool>>,
    highlight: OnceCell<Highlight>,
}

/// Vista desde la que se señala, en píxeles.
#[derive(Clone, Copy)]
pub struct Viewpoint {
    pub camera: Camera,
    pub size: (f32, f32),
    pub mouse: (f32, f32),
}

fn pointer(view: &Viewpoint) -> Pointer {
    Pointer { camera: native(&view.camera), size: view.size.into(), mouse: view.mouse.into() }
}

fn sides(face: &[u32]) -> impl Iterator<Item = Edge> {
    face.iter().zip(face.iter().cycle().skip(1)).map(|(&a, &b)| edge(a, b))
}

impl EditState {
    pub fn new(id: ObjectId, source: &Arc<Mesh>) -> Result<EditState, String> {
        if source.face_count() > MAX_FACES {
            return Err(format!("La malla tiene más de {MAX_FACES} caras y no se puede editar"));
        }
        let mesh = EditMesh::from(&**source);
        Ok(EditState {
            id,
            mode: Mode::Vertex,
            edges: mesh.edges(),
            mesh,
            selection: Selection::default(),
            source: source.clone(),
            derived: Derived::default(),
        })
    }

    /// Se pone al día si la malla ha cambiado por fuera, por ejemplo al deshacer.
    pub fn sync(&mut self, source: &Arc<Mesh>) {
        if !Arc::ptr_eq(&self.source, source) {
            self.source = source.clone();
            self.mesh = EditMesh::from(&**source);
            self.edges = self.mesh.edges();
            self.keep_valid_selection();
        }
    }

    /// Todo lo que cambia la selección o las caras acaba aquí.
    fn choose(&mut self, selection: Selection) {
        self.selection = selection;
        self.derived = Derived::default();
    }

    pub fn restore(&mut self, selection: Selection) {
        self.choose(selection);
        self.keep_valid_selection();
    }

    fn keep_valid_selection(&mut self) {
        // El núcleo se salta lo que no está en la malla.
        self.choose(self.items(self.chosen_as(self.mode)));
    }

    /// Adopta una malla nueva y devuelve la que debe guardar el documento.
    pub fn replace(&mut self, mesh: EditMesh) -> Result<Arc<Mesh>, String> {
        self.source = Arc::new(mesh.to_mesh()?);
        // Al arrastrar un bisel solo cambian las posiciones.
        if mesh.faces != self.mesh.faces {
            self.edges = mesh.edges();
        }
        self.mesh = mesh;
        self.keep_valid_selection();
        Ok(self.source.clone())
    }

    /// Cambia solo posiciones, sin rehacer la lista de aristas.
    pub fn place(&mut self, moved: impl Iterator<Item = (u32, Vec3)>) -> Result<Arc<Mesh>, String> {
        moved.for_each(|(v, p)| self.mesh.positions[v as usize] = p);
        self.moved()
    }

    /// Lo mismo, si `shift` puede mover los vértices. Si no, todo sigue como estaba.
    pub fn shift(&mut self, shift: impl FnOnce(&mut [[f32; 3]]) -> bool) -> Option<Result<Arc<Mesh>, String>> {
        if !shift(Vec3::arrays_mut(&mut self.mesh.positions)) {
            self.mesh.positions.copy_from_slice(self.source.positions());
            return None;
        }
        Some(self.moved())
    }

    fn moved(&mut self) -> Result<Arc<Mesh>, String> {
        self.source = Arc::new(self.mesh.moved(&self.source)?);
        Ok(self.source.clone())
    }

    fn model(&self, to_world: &Affine) -> Model<'_> {
        Model {
            positions: Vec3::arrays(&self.mesh.positions),
            corners: self.mesh.faces.corners(),
            ends: self.mesh.faces.ends(),
            edges: &self.edges,
            triangles: self.source.triangles(),
            to_world: to_world.columns(),
        }
    }

    // ----------------------------------------------------------- selección

    fn chosen(&self) -> Chosen<'_> {
        Chosen { mode: self.mode, items: &self.selection.0 }
    }

    /// Números de los elementos de un modo que corresponden a lo seleccionado.
    fn chosen_as(&self, mode: Mode) -> Vec<u32> {
        self.model(&Affine::IDENTITY).select_as(&self.chosen(), mode)
    }

    /// Elementos del modo actual, por sus números en orden.
    fn items(&self, numbers: Vec<u32>) -> Selection {
        match self.mode {
            Mode::Edge => Selection(numbers.iter().flat_map(|&e| self.edges[e as usize]).collect()),
            _ => Selection(numbers),
        }
    }

    pub fn vertices(&self) -> &[u32] {
        self.derived.vertices.get_or_init(|| self.chosen_as(Mode::Vertex))
    }

    pub fn edges(&self) -> Vec<Edge> {
        self.chosen_as(Mode::Edge).into_iter().map(|e| self.edges[e as usize]).collect()
    }

    /// Caras seleccionadas: en los otros modos, las que tienen todo su contorno.
    pub fn faces(&self) -> &[usize] {
        self.derived.faces.get_or_init(|| self.chosen_as(Mode::Face).into_iter().map(|f| f as usize).collect())
    }

    /// Las seleccionadas o, si no hay ninguna, todas.
    pub fn faces_or_all(&self) -> &[usize] {
        match self.faces() {
            [] => self.derived.all_faces.get_or_init(|| (0..self.mesh.faces.len()).collect()),
            some => some,
        }
    }

    /// De más a menos detalle solo quedan los elementos completos.
    pub fn set_mode(&mut self, mode: Mode) {
        let numbers = self.chosen_as(mode);
        self.mode = mode;
        self.choose(self.items(numbers));
    }

    pub fn select_faces(&mut self, faces: &[usize]) {
        self.choose(Selection::of_faces(self.mode, &self.mesh, faces));
    }

    /// En modo cara pasa a modo arista, que sí puede mostrarlas.
    pub fn select_edges(&mut self, edges: &[Edge]) {
        if self.mode == Mode::Face {
            self.mode = Mode::Edge;
        }
        self.choose(Selection::of_edges(self.mode, edges));
    }

    pub fn select_vertex(&mut self, vertex: Option<u32>) {
        let vertex = vertex.filter(|_| self.mode == Mode::Vertex);
        self.choose(Selection(vertex.into_iter().collect()));
    }

    pub fn is_empty(&self) -> bool {
        self.selection.0.is_empty()
    }

    /// Selecciona todo, o nada si ya había algo seleccionado.
    pub fn toggle_all(&mut self) {
        let count = match self.mode {
            _ if !self.is_empty() => 0,
            Mode::Vertex => self.mesh.positions.len(),
            Mode::Edge => self.edges.len(),
            Mode::Face => self.mesh.faces.len(),
        };
        self.choose(self.items((0..count as u32).collect()));
    }

    /// Selecciona lo que hay bajo el ratón. Con `add` se suma a la selección, o
    /// se quita si ya estaba.
    pub fn click(&mut self, view: &Viewpoint, to_world: &Affine, add: bool) {
        let found = self.pick(self.mode, view, to_world);
        let mut numbers = if add { self.chosen_as(self.mode) } else { Vec::new() };
        if let Some(found) = found {
            match numbers.binary_search(&found) {
                Ok(at) => _ = numbers.remove(at),
                Err(at) => numbers.insert(at, found),
            }
        }
        self.choose(self.items(numbers));
    }

    /// Extiende la selección. Falso si no hay de dónde: un bucle necesita una arista.
    pub fn spread(&mut self, how: Spread) -> bool {
        let numbers = self.model(&Affine::IDENTITY).spread(&self.chosen(), how, self.mode);
        if numbers.is_empty() && matches!(how, Spread::Loop | Spread::Ring) {
            return false;
        }
        self.choose(self.items(numbers));
        true
    }

    /// Selecciona el bucle o el anillo que pasa por la arista que hay bajo el ratón; entre
    /// caras, la tira que la cruza. Con `add` se suma a la selección.
    pub fn click_loop(&mut self, how: Spread, view: &Viewpoint, to_world: &Affine, add: bool) {
        let found = match self.mode {
            Mode::Face => {
                let face = self.pick(Mode::Face, view, to_world);
                face.and_then(|f| self.model(to_world).side(&pointer(view), f))
            }
            _ => self.pick(Mode::Edge, view, to_world),
        };
        let Some(found) = found else { return };
        let start = Chosen { mode: Mode::Edge, items: &self.edges[found as usize] };
        let mut numbers = self.model(to_world).spread(&start, how, self.mode);
        if add {
            numbers.extend(self.chosen_as(self.mode));
        }
        self.choose(self.items(Selection::of(numbers).0));
    }

    /// Vértices que siguen a los elegidos hasta `radius`, y cuánto, desde las posiciones
    /// de otra malla con las mismas caras.
    pub fn soft(&self, from: &EditMesh, to_world: &Affine, chosen: &[u32], radius: f32) -> (Vec<u32>, Vec<f32>) {
        Model { positions: Vec3::arrays(&from.positions), ..self.model(to_world) }.soft(chosen, radius)
    }

    /// Las posiciones con lo elegido, o todo, más parejo.
    pub fn relaxed(&self, times: u32) -> Vec<Vec3> {
        let all: Vec<u32>;
        let chosen = match self.vertices() {
            [] => {
                all = (0..self.mesh.positions.len() as u32).collect();
                &all
            }
            some => some,
        };
        Vec3::list(&self.model(&Affine::IDENTITY).relaxed(chosen, times))
    }

    /// Marcas para saber qué elementos del modo actual se ven.
    pub fn probes(&self, to_world: &Affine, list: &mut Vec<Mark>) {
        Mark::fill(list, |list| self.model(to_world).probes(self.mode, list))
    }

    /// Selecciona los elementos de `probes` que se ven y están en un recuadro de la
    /// vista: izquierda, arriba, derecha y abajo.
    pub fn select_seen(
        &mut self,
        to_world: &Affine,
        seen: &[bool],
        camera: &Camera,
        size: (f32, f32),
        area: [f32; 4],
        add: bool,
    ) {
        let mut probes = Vec::new();
        self.model(to_world).probes(self.mode, &mut probes);
        let mut numbers = if add { self.chosen_as(self.mode) } else { Vec::new() };
        numbers.extend(select::inside(self.mode, &probes, seen, &native(camera), size.into(), area));
        self.choose(self.items(Selection::of(numbers).0));
    }

    /// Posición del vértice visible más cercano al ratón, o la del propio ratón.
    pub fn snap(&self, view: &Viewpoint, to_world: &Affine) -> (f32, f32) {
        let found = self.pick(Mode::Vertex, view, to_world);
        let place = |v: u32| {
            let p = to_world.point(self.mesh.positions[v as usize]);
            project(&view.camera, p, view.size.0, view.size.1)
        };
        found.and_then(place).unwrap_or(view.mouse)
    }

    fn pick(&self, mode: Mode, view: &Viewpoint, to_world: &Affine) -> Option<u32> {
        self.model(to_world).pick(&pointer(view), mode)
    }

    // -------------------------------------------------------------- dibujo

    /// Por triángulo, si pertenece a una cara seleccionada.
    pub fn highlighted(&self) -> &[bool] {
        self.derived.lit.get_or_init(|| self.model(&Affine::IDENTITY).lit(&self.chosen()))
    }

    /// Lo que se dibuja encima de la malla.
    pub fn wires(&self, to_world: &Affine) -> Wires<'_> {
        let model = self.model(to_world);
        model.wires(self.derived.highlight.get_or_init(|| model.highlight(&self.chosen())))
    }
}
