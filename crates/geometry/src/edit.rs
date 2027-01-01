//! Operaciones de modelado sobre polígonos.
//!
//! Cada operación deja una malla válida o devuelve un error sin tocar nada. Las
//! caras existentes conservan su índice y las nuevas se añaden al final.

use crate::{Faces, Mesh, Uv, VALID};
use edilpir_kernels::geometry::{self as native, Input, Op, Output};
use edilpir_math::Vec3;
use std::collections::HashSet;

/// Arista sin dirección: el índice menor primero.
pub type Edge = [u32; 2];

#[derive(Clone, Debug, Default, PartialEq)]
pub struct EditMesh {
    pub positions: Vec<Vec3>,
    pub faces: Faces,
    /// De todas las esquinas, en el orden de `faces.corners()`, o vacío si la
    /// malla no tiene.
    pub uvs: Vec<Uv>,
}

impl From<&Mesh> for EditMesh {
    fn from(mesh: &Mesh) -> EditMesh {
        let faces = mesh.polygons().cloned().unwrap_or_else(|| Faces::from_triangles(mesh.triangles()));
        EditMesh { positions: mesh.positions().to_vec(), faces, uvs: mesh.corner_uvs() }
    }
}

pub fn edge(a: u32, b: u32) -> Edge {
    [a.min(b), a.max(b)]
}

fn indices(list: &[usize]) -> Vec<u32> {
    list.iter().map(|&i| i as u32).collect()
}

impl EditMesh {
    pub(crate) fn input(&self, op: Op) -> Input<'_> {
        Input {
            op,
            positions: Vec3::arrays(&self.positions),
            corners: self.faces.corners(),
            ends: self.faces.ends(),
            uvs: &self.uvs,
            ..Default::default()
        }
    }

    /// Para lo que solo puede fallar con índices que no son de esta malla.
    pub(crate) fn ask(&self, input: Input) -> Output {
        native::run(&input).expect(VALID)
    }

    /// Se queda con la malla del resultado, si trae una.
    pub(crate) fn take(&mut self, output: &Output) {
        if output.changed() {
            self.positions = Vec3::list(output.positions());
            self.faces = Faces::from_native(output.corners(), output.ends());
            self.uvs = output.uvs().to_vec();
        }
    }

    /// Falla si alguna posición no es finita.
    pub fn to_mesh(&self) -> Result<Mesh, String> {
        let output = native::run(&self.input(Op::Finish))?;
        Ok(Mesh::finished(&output, self.positions.clone(), self.faces.clone()))
    }

    /// Aristas únicas y ordenadas.
    pub fn edges(&self) -> Vec<Edge> {
        self.ask(self.input(Op::Edges)).picked().as_chunks().0.to_vec()
    }

    /// Normal de una cara; su longitud es el doble del área.
    pub fn normal(&self, face: usize) -> Vec3 {
        Vec3::from_array(native::polygon_normal(Vec3::arrays(&self.positions), &self.faces[face]))
    }

    /// Separa la región formada por las caras y la une al resto con paredes. No
    /// la desplaza. Los índices de las caras no cambian.
    pub fn extrude_faces(&mut self, region: &[usize]) {
        let list = indices(region);
        let output = self.ask(Input { list: &list, ..self.input(Op::ExtrudeFaces) });
        self.take(&output);
    }

    /// Prolonga aristas del borde con caras nuevas y devuelve las aristas nuevas.
    pub fn extrude_edges(&mut self, edges: &[Edge]) -> Result<Vec<Edge>, String> {
        let output = native::run(&Input { list: edges.as_flattened(), ..self.input(Op::ExtrudeEdges) })?;
        self.take(&output);
        Ok(output.picked().as_chunks().0.to_vec())
    }

    /// Crea dentro de cada cara otra a la distancia indicada de sus lados.
    pub fn inset(&mut self, region: &[usize], amount: f32) {
        let list = indices(region);
        let input = Input { list: &list, numbers: [amount, 0.0, 0.0, 0.0], ..self.input(Op::Inset) };
        let output = self.ask(input);
        self.take(&output);
    }

    /// Como `to_mesh`, cuando respecto a `old` solo han cambiado de sitio los vértices.
    pub fn moved(&self, old: &Mesh) -> Result<Mesh, String> {
        let output = native::run(&Input { list: old.triangles.as_flattened(), ..self.input(Op::Still) })?;
        if output.number() != Some(1) {
            return self.to_mesh();
        }
        Ok(old.placed(self.positions.clone(), &output))
    }

    /// Los vértices que añade `inset`, en su orden, sin rehacer la malla.
    pub fn inset_points(&self, region: &[usize], amount: f32) -> Vec<Vec3> {
        let list = indices(region);
        let counts = [1, 0, 0, 0, 0];
        let input = Input { list: &list, counts, numbers: [amount, 0.0, 0.0, 0.0], ..self.input(Op::Inset) };
        Vec3::list(self.ask(input).positions())
    }

    /// Sustituye cada arista por una banda de anchura `width`, plana o redondeada
    /// con varios `segments`. Devuelve la primera cara nueva; las siguientes
    /// también lo son.
    pub fn bevel(&mut self, edges: &[Edge], width: f32, segments: usize) -> Result<usize, String> {
        let input = Input {
            list: edges.as_flattened(),
            counts: [segments as u32, 0, 0, 0, 0],
            numbers: [width, 0.0, 0.0, 0.0],
            ..self.input(Op::Bevel)
        };
        let first = self.faces.len();
        let output = native::run(&input)?;
        self.take(&output);
        Ok(first)
    }

    /// Corta en dos la tira de cuadrados que cruza la arista. Devuelve las
    /// aristas nuevas.
    pub fn loop_cut(&mut self, start: Edge) -> Result<Vec<Edge>, String> {
        let output = native::run(&Input { list: &start, ..self.input(Op::LoopCut) })?;
        self.take(&output);
        Ok(output.picked().as_chunks().0.to_vec())
    }

    /// Une vértices en su punto medio y devuelve el resultante, si queda alguna
    /// cara que lo use.
    pub fn merge(&mut self, vertices: &[u32]) -> Option<u32> {
        if vertices.is_empty() {
            return None;
        }
        let output = self.ask(Input { list: vertices, ..self.input(Op::Merge) });
        self.take(&output);
        output.number()
    }

    /// Crea una cara con los vértices dados, en orden alrededor de su centro.
    /// Se orienta como sus vecinas o, si no tiene, hacia `toward`.
    pub fn fill(&mut self, vertices: &[u32], toward: Vec3) -> Result<usize, String> {
        let numbers = [toward.x, toward.y, toward.z, 0.0];
        let output = native::run(&Input { list: vertices, numbers, ..self.input(Op::Fill) })?;
        self.take(&output);
        Ok(self.faces.len() - 1)
    }

    /// Une con una tira de caras dos bordes: los de unas caras, que se quitan, o los de unas
    /// aristas. Devuelve la primera cara nueva; las siguientes también lo son.
    pub fn bridge(&mut self, faces: &[usize], edges: &[Edge]) -> Result<usize, String> {
        let mut list = indices(faces);
        list.extend(edges.as_flattened());
        let input = Input { list: &list, counts: [faces.len() as u32, 0, 0, 0, 0], ..self.input(Op::Bridge) };
        let output = native::run(&input)?;
        self.take(&output);
        Ok(output.number().unwrap_or(0) as usize)
    }

    /// Da la vuelta a unas caras.
    pub fn flip(&mut self, faces: &[usize]) {
        let list = indices(faces);
        let output = self.ask(Input { list: &list, ..self.input(Op::Flip) });
        self.take(&output);
    }

    /// Pone todas mirando hacia fuera. Devuelve cuántas miraban mal.
    pub fn orient(&mut self) -> usize {
        let output = self.ask(self.input(Op::Orient));
        self.take(&output);
        output.number().unwrap_or(0) as usize
    }

    pub fn delete_faces(&mut self, faces: &HashSet<u32>) {
        let list: Vec<u32> = faces.iter().copied().filter(|&f| (f as usize) < self.faces.len()).collect();
        let output = self.ask(Input { list: &list, ..self.input(Op::DeleteFaces) });
        self.take(&output);
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::collections::HashMap;
    use crate::{cube, cylinder, plane, torus};
    use edilpir_math::vec3;

    pub fn volume(mesh: &Mesh) -> f32 {
        let p = mesh.positions();
        mesh.triangles()
            .iter()
            .map(|t| {
                let [a, b, c] = t.map(|i| p[i as usize]);
                a.dot(b.cross(c)) / 6.0
            })
            .sum()
    }

    /// Cara de cada lado con dirección. Falla si dos lo comparten.
    fn directed(mesh: &EditMesh) -> HashMap<(u32, u32), usize> {
        let mut map = HashMap::new();
        for (f, face) in mesh.faces.iter().enumerate() {
            for i in 0..face.len() {
                let side = (face[i], face[(i + 1) % face.len()]);
                assert!(map.insert(side, f).is_none(), "hay más de dos caras en una arista");
            }
        }
        map
    }

    /// Cada arista une exactamente dos caras de orientación coherente, ninguna
    /// cara repite vértices y no hay vértices sueltos.
    pub fn assert_closed(mesh: &EditMesh) {
        let directed = directed(mesh);
        assert!(directed.keys().all(|&(a, b)| directed.contains_key(&(b, a))), "malla abierta");
        for face in mesh.faces.iter() {
            let unique: HashSet<_> = face.iter().collect();
            assert!(face.len() >= 3 && unique.len() == face.len(), "cara no válida: {face:?}");
        }
        let used: HashSet<u32> = mesh.faces.corners().iter().copied().collect();
        assert_eq!(used.len(), mesh.positions.len(), "hay vértices sueltos");
    }

    fn euler(mesh: &EditMesh) -> isize {
        mesh.positions.len() as isize - mesh.edges().len() as isize + mesh.faces.len() as isize
    }

    fn volume_of(mesh: &EditMesh) -> f32 {
        volume(&mesh.to_mesh().unwrap())
    }

    #[test]
    fn extruding_a_region_adds_its_volume() {
        // Dos caras vecinas de un cubo de lado 2: suben juntas, sin pared entre ellas.
        let mut mesh = EditMesh::from(&cube(2.0));
        let (front, top) = (0, 4);
        mesh.extrude_faces(&[front]);
        for &v in &mesh.faces[front] {
            mesh.positions[v as usize].z += 1.0;
        }
        assert_closed(&mesh);
        assert!((volume_of(&mesh) - 12.0).abs() < 1e-4);
        mesh.extrude_faces(&[front, top]);
        assert_closed(&mesh);
        assert_eq!(euler(&mesh), 2);
    }

    #[test]
    fn inset_points_are_the_ones_inset_adds() {
        let base = EditMesh::from(&crate::torus(1.0, 0.4, 7, 5));
        for amount in [0.01, 0.1, 9.0] {
            let mut mesh = base.clone();
            mesh.inset(&[3, 0, 8, 3], amount);
            assert_eq!(mesh.positions[base.positions.len()..], base.inset_points(&[3, 0, 8, 3], amount));
        }
    }

    #[test]
    fn moving_vertices_shares_the_rest_only_if_it_is_still_valid() {
        let mut mesh = EditMesh::from(&cube(2.0));
        let old = mesh.to_mesh().unwrap();
        mesh.positions.iter_mut().for_each(|p| *p = *p * 2.0);
        let same = mesh.moved(&old).unwrap();
        assert_eq!(same, mesh.to_mesh().unwrap());
        assert!(std::ptr::eq(same.triangles(), old.triangles()));
        // Al hundir una esquina, su cara se parte por la otra diagonal.
        let corner = mesh.faces[0][old.triangles()[0].iter().position(|v| old.triangles()[1].contains(v)).unwrap()];
        mesh.positions[corner as usize] = mesh.positions[corner as usize] * 0.1;
        let bent = mesh.moved(&old).unwrap();
        assert_eq!(bent, mesh.to_mesh().unwrap());
        assert_ne!(bent.triangles(), old.triangles());
        mesh.positions[0].x = f32::NAN;
        assert!(mesh.moved(&old).is_err());
    }

    #[test]
    fn inset_keeps_the_surface_flat() {
        let mut mesh = EditMesh::from(&cube(2.0));
        mesh.inset(&[0, 1, 4], 0.25);
        assert_closed(&mesh);
        assert!((volume_of(&mesh) - 8.0).abs() < 1e-4);
        assert!((mesh.normal(0).length() * 0.5 - 1.5 * 1.5).abs() < 1e-4);
        // Un valor enorme no le da la vuelta a la cara.
        mesh.inset(&[2], 1e6);
        assert!(mesh.normal(2).x > 0.0);
    }

    #[test]
    fn bevel_cases_stay_closed() {
        let original = EditMesh::from(&cube(2.0));
        let edges = original.edges();
        let selections: Vec<Vec<Edge>> = (1..1u32 << 12)
            .step_by(7)
            .map(|bits| (0..12).filter(|i| bits >> i & 1 == 1).map(|i| edges[i]).collect())
            .collect();
        for selected in selections {
            let mut mesh = original.clone();
            mesh.bevel(&selected, 0.3, 1).unwrap();
            let mut round = original.clone();
            round.bevel(&selected, 0.3, 3).unwrap();
            assert_closed(&round);
            assert_eq!(euler(&round), 2);
            assert!((volume_of(&mesh)..8.0).contains(&volume_of(&round)), "{selected:?}");
            assert_closed(&mesh);
            assert_eq!(euler(&mesh), 2);
            let v = volume_of(&mesh);
            assert!(v < 8.0 && v > 5.0, "{selected:?}: {v}");
        }
        // Una sola arista quita un prisma triangular exacto.
        let mut mesh = original.clone();
        mesh.bevel(&edges[..1], 0.5, 1).unwrap();
        assert!((volume_of(&mesh) - (8.0 - 0.25)).abs() < 1e-4);
    }

    #[test]
    fn beveling_a_whole_cube_makes_exact_rounded_corners() {
        let mut mesh = EditMesh::from(&cube(2.0));
        mesh.bevel(&mesh.edges(), 0.5, 32).unwrap();
        assert_closed(&mesh);
        // Cada punto de la superficie está a 0,5 del cubo interior de lado 1.
        for p in &mesh.positions {
            let out = |v: f32| (v.abs() - 0.5).max(0.0);
            let distance = out(p.x).hypot(out(p.y)).hypot(out(p.z));
            assert!((distance - 0.5).abs() < 1e-3, "{p:?}: {distance}");
        }
        // Y sin arrugas: las caras vecinas apenas cambian de dirección.
        let directed = directed(&mesh);
        for (&(a, b), &f) in &directed {
            let g = directed[&(b, a)];
            let turn = mesh.normal(f).normalized().dot(mesh.normal(g).normalized());
            assert!(turn > 0.99, "{turn}");
        }
        let pi = std::f32::consts::PI;
        let exact = 1.0 + 3.0 + 12.0 * pi / 16.0 + pi / 6.0;
        assert!((volume_of(&mesh) - exact).abs() < 0.01, "{} {exact}", volume_of(&mesh));
    }

    /// Cuatro o más biseles en un vértice: pirámide y polo de una bipirámide.
    #[test]
    fn rounded_corners_with_many_sides_bulge_smoothly() {
        for n in [4, 7] {
            let ring = (0..n).map(|i| {
                let a = i as f32 * std::f32::consts::TAU / n as f32;
                Vec3 { x: a.cos(), y: 0.0, z: -a.sin() }
            });
            let positions = ring.chain([Vec3::Y, Vec3::Y * -1.0]).collect();
            let mut mesh = EditMesh { positions, faces: Faces::default(), uvs: Vec::new() };
            for i in 0..n {
                let j = (i + 1) % n;
                [[i, j, n], [j, i, n + 1]].iter().for_each(|f| mesh.faces.push(f));
            }
            assert_closed(&mesh);
            let before = volume_of(&mesh);
            assert!(before > 0.0);
            mesh.bevel(&mesh.edges(), 0.1, 8).unwrap();
            assert_closed(&mesh);
            assert_eq!(euler(&mesh), 2);
            assert!((before * 0.8..before).contains(&volume_of(&mesh)));
            let directed = directed(&mesh);
            for (&(a, b), &f) in &directed {
                let g = directed[&(b, a)];
                let turn = mesh.normal(f).normalized().dot(mesh.normal(g).normalized());
                assert!(turn > 0.5, "{n} lados: {turn}");
            }
        }
    }

    #[test]
    fn bevel_works_with_valence_four_and_rejects_borders() {
        let mut mesh = EditMesh::from(&torus(1.0, 0.4, 12, 8));
        let edges = mesh.edges();
        mesh.bevel(&[edges[0], edges[5], edges[40]], 0.05, 4).unwrap();
        assert_closed(&mesh);
        assert_eq!(euler(&mesh), 0);
        let open = EditMesh::from(&plane(1.0));
        let mut copy = open.clone();
        assert!(copy.bevel(&open.edges()[..1], 0.1, 2).is_err());
        assert_eq!(copy, open);
    }

    #[test]
    fn beveling_edges_without_length_stays_finite() {
        let mut mesh = EditMesh::from(&cube(2.0));
        mesh.positions[1] = mesh.positions[0];
        mesh.bevel(&mesh.edges(), 0.3, 4).unwrap();
        assert!(mesh.to_mesh().is_ok());
    }

    #[test]
    fn loop_cut_goes_around_and_stops_at_other_faces() {
        let mut mesh = EditMesh::from(&cube(2.0));
        let first = mesh.edges()[0];
        assert_eq!(mesh.loop_cut(first).unwrap().len(), 4);
        assert_closed(&mesh);
        assert_eq!((mesh.positions.len(), mesh.faces.len()), (12, 10));
        assert!((volume_of(&mesh) - 8.0).abs() < 1e-4);

        // En un cilindro, cortar a lo largo llega a las tapas.
        let mut mesh = EditMesh::from(&cylinder(1.0, 2.0, 8));
        assert_eq!(mesh.loop_cut(edge(0, 1)).unwrap().len(), 1);
        assert_closed(&mesh);
        assert_eq!(mesh.faces[0].len(), 9);
    }

    #[test]
    fn delete_fill_merge_and_border_extrusion() {
        let mut mesh = EditMesh::from(&cube(2.0));
        let hole = mesh.faces[4].to_vec();
        mesh.delete_faces(&HashSet::from([4]));
        assert_eq!(mesh.fill(&hole, Vec3::ZERO), Ok(5));
        assert_closed(&mesh);
        assert!((volume_of(&mesh) - 8.0).abs() < 1e-4);
        assert!(mesh.fill(&hole, Vec3::ZERO).is_err());

        let e = mesh.edges()[0];
        mesh.merge(&e).unwrap();
        assert_closed(&mesh);
        assert_eq!(mesh.positions.len(), 7);

        let mut sheet = EditMesh::from(&plane(1.0));
        let border = sheet.edges();
        assert_eq!(sheet.extrude_edges(&border).unwrap().len(), 4);
        assert_eq!((sheet.positions.len(), sheet.faces.len()), (8, 5));
        directed(&sheet);
        assert!(mesh.extrude_edges(&[mesh.edges()[0]]).is_err());
    }

    /// Los cuadrados simétricos tienen las dos diagonales empatadas: el redondeo no debe
    /// elegir otra al mover la malla, que obligaría a rehacer todos los triángulos.
    #[test]
    fn moving_a_mesh_keeps_its_triangles() {
        let old = torus(1.0, 0.4, 200, 100);
        let mut mesh = EditMesh::from(&old);
        for step in 1..20 {
            let (sin, cos) = (step as f32 * 0.37).sin_cos();
            for (p, q) in mesh.positions.iter_mut().zip(old.positions()) {
                *p = vec3(q.x * cos - q.y * sin + 0.73, q.x * sin + q.y * cos - 0.31, q.z + 0.17 * step as f32);
            }
            assert_eq!(mesh.moved(&old).unwrap().triangles(), old.triangles(), "paso {step}");
        }
    }

    /// Cadenas largas de operaciones al azar sobre un cubo.
    #[test]
    fn bridges_join_faces_borders_and_open_edges() {
        // De lado a lado de un cubo: queda un agujero que lo atraviesa.
        let mut mesh = EditMesh::from(&cube(2.0));
        mesh.inset(&[0, 1], 0.5);
        let first = mesh.bridge(&[0, 1], &[]).unwrap();
        assert_eq!(mesh.faces.len() - first, 4);
        assert_closed(&mesh);
        assert_eq!(euler(&mesh), 0);
        assert!((volume_of(&mesh) - 6.0).abs() < 1e-4, "{}", volume_of(&mesh));
        // Dos cilindros, con distinto número de lados, uno frente a otro.
        for (one, two) in [(12, 12), (12, 7), (5, 64), (3, 100)] {
            let (a, b) = (cylinder(1.0, 2.0, one), cylinder(1.0, 2.0, two));
            let mut positions = a.positions().to_vec();
            positions.extend(b.positions().iter().map(|&p| p + vec3(0.0, 5.0, 0.0)));
            let list = |m: &Mesh, shift: u32| {
                EditMesh::from(m).faces.iter().map(|f| f.iter().map(|v| v + shift).collect::<Vec<u32>>()).collect::<Vec<_>>()
            };
            let mut faces = list(&a, 0);
            let middle = faces.len();
            faces.extend(list(&b, a.positions().len() as u32));
            let mut mesh = EditMesh { positions, faces: Faces::from_iter(faces), uvs: Vec::new() };
            let ends: Vec<usize> = (0..mesh.faces.len())
                .filter(|&f| {
                    let n = mesh.normal(f).normalized();
                    if f < middle { n.y > 0.9 } else { n.y < -0.9 }
                })
                .collect();
            let before = volume_of(&mesh);
            let first = mesh.bridge(&ends, &[]).unwrap();
            assert_eq!(mesh.faces.len() - first, one.max(two) as usize);
            assert_closed(&mesh);
            assert_eq!(euler(&mesh), 2);
            // Entre los dos cabe un cilindro de alto 3, menos lo que se pierda en los lados.
            let more = volume_of(&mesh) - before;
            assert!(more > 3.0 && more < 9.5, "{one} {two}: {more}");
        }
        // Dos bordes abiertos de un plano partido.
        let mut mesh = EditMesh::from(&plane(1.0));
        let far = mesh.positions.iter().map(|&p| p + vec3(2.0, 0.0, 0.0)).collect::<Vec<_>>();
        mesh.positions.extend(far);
        mesh.faces = Faces::from_iter([vec![0, 1, 2, 3], vec![4, 5, 6, 7]]);
        let first = mesh.bridge(&[], &[edge(2, 3), edge(4, 5)]).unwrap();
        assert!(mesh.faces.len() == 3 && mesh.normal(first).y > 0.0);
        assert!((mesh.normal(first).length() - 2.0).abs() < 1e-5);
        // Lo que no son dos bordes no cambia nada.
        let before = mesh.clone();
        for edges in [&[edge(0, 1)][..], &[edge(0, 1), edge(0, 3), edge(1, 2)], &[edge(0, 3), edge(4, 7), edge(6, 7)]] {
            let done = mesh.bridge(&[], edges);
            assert!(done.is_ok() || mesh == before, "{edges:?}");
        }
        assert!(mesh.clone().bridge(&[], &[edge(2, 3), edge(4, 5)]).is_err());
    }

    #[test]
    fn random_modeling_keeps_the_mesh_closed() {
        let mut seed = 7u32;
        let mut random = |below: usize| {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            (seed >> 8) as usize % below
        };
        for round in 0..60 {
            let mut mesh = EditMesh::from(&cube(2.0));
            for _ in 0..12 {
                let f = random(mesh.faces.len());
                let edges = mesh.edges();
                let e = edges[random(edges.len())];
                match random(4) {
                    0 => {
                        let push = mesh.normal(f).normalized() * 0.3;
                        mesh.extrude_faces(&[f]);
                        for &v in &mesh.faces[f] {
                            mesh.positions[v as usize] += push;
                        }
                    }
                    1 => mesh.inset(&[f], 0.1),
                    2 => {
                        mesh.bevel(&[e, edges[random(edges.len())]], 0.05, 1 + random(3)).unwrap();
                    }
                    _ => {
                        let before = mesh.clone();
                        if mesh.loop_cut(e).is_err() {
                            assert_eq!(mesh, before, "un error no debe modificar nada");
                        }
                    }
                }
                assert_closed(&mesh);
                assert_eq!(euler(&mesh), 2, "ronda {round}");
            }
        }
    }
}
