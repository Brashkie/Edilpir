//! Aspecto de un objeto: el del panel y el que calculan los nodos de su material.

use crate::store::{NONE, Nodes};
use crate::{Material, Object, Pattern, Texture};
use edilpir_kernels::raster::Level;
use edilpir_kernels::shader::{self, Average, Node};
use edilpir_kernels::{self as kernels, Look};
use edilpir_math::Vec3;
use std::cell::RefCell;
use std::sync::Arc;

/// Una media ya calculada y todo de lo que depende, que así sigue vivo.
struct Known {
    nodes: Nodes,
    material: Material,
    texture: Option<Arc<Texture>>,
    bounds: [Vec3; 2],
    average: Average,
}

impl Object {
    /// Los nodos del material: cada uno usa solo los anteriores y el último es el
    /// resultado. Sin nodos, el material es el del panel.
    pub fn nodes(&self) -> &[Node] {
        &self.nodes
    }

    /// Si no se pueden calcular, el objeto no cambia.
    pub fn set_nodes(&mut self, nodes: &[Node]) -> Result<(), String> {
        if !shader::check(nodes) {
            return Err("Los nodos del material no son válidos".into());
        }
        self.nodes = nodes.into();
        Ok(())
    }

    /// Si una salida del material, en el orden del nodo final, sale de los nodos.
    pub fn is_linked(&self, output: usize) -> bool {
        self.nodes.last().is_some_and(|n| n.links[output] != NONE)
    }

    /// Color y dibujo para el núcleo. Solo vale mientras el objeto no cambie.
    pub fn look(&self) -> Look {
        let m = &self.material;
        let unit = |color: [f32; 3]| color.map(|c| c.clamp(0.0, 1.0));
        let (pattern, image) = match (m.pattern, &self.texture) {
            (Pattern::Checker, _) => (kernels::PATTERN_CHECKER, None),
            (Pattern::Noise, _) => (kernels::PATTERN_NOISE, None),
            (Pattern::Image, Some(texture)) => (0, Level::new(&texture.levels[0])),
            _ => (0, None),
        };
        let mapped = m.mapped && self.mesh.uvs().is_some();
        Look::new(pattern, unit(m.color), unit(m.second), m.pattern_scale, mapped, image, &self.nodes)
    }

    /// Cambia los nodos por el material medio, para programas que no los conocen.
    pub(crate) fn bake_nodes(&mut self) {
        let average = self.average();
        let m = &mut self.material;
        (m.roughness, m.metallic, m.glass) = (average.roughness, average.metallic, average.glass);
        m.emission *= average.glow;
        if self.is_linked(0) {
            let m = &mut self.material;
            (m.color, m.pattern) = (average.color, Pattern::Plain);
            self.texture = None;
        }
        self.nodes = Nodes::default();
    }

    /// Color representativo, para lo que no necesita el dibujo.
    pub fn average_color(&self) -> [f32; 3] {
        if self.is_linked(0) { self.average().color } else { self.plain_average() }
    }

    fn plain_average(&self) -> [f32; 3] {
        let m = &self.material;
        match (m.pattern, &self.texture) {
            (Pattern::Checker | Pattern::Noise, _) => [0, 1, 2].map(|i| (m.color[i] + m.second[i]) * 0.5),
            (Pattern::Image, Some(t)) => [0, 1, 2].map(|i| m.color[i] * t.mean[i]),
            _ => m.color,
        }
    }

    /// El material sin lo que cambia de un punto a otro.
    pub fn average(&self) -> Average {
        thread_local!(static LAST: RefCell<Option<Known>> = const { RefCell::new(None) });
        let m = &self.material;
        let plain = Average {
            color: self.plain_average(),
            roughness: m.roughness.clamp(0.0, 1.0),
            metallic: m.metallic.clamp(0.0, 1.0),
            glass: m.glass.clamp(0.0, 1.0),
            glow: 1.0,
        };
        if self.nodes.is_empty() {
            return plain;
        }
        let bounds = if m.mapped && self.mesh.uvs().is_some() {
            [Vec3::ZERO, Vec3::ONE]
        } else {
            self.mesh.bounds().unwrap_or_default().into()
        };
        // Las copias de un objeto suelen ir seguidas, y se pregunta en cada fotograma.
        LAST.with_borrow_mut(|last| {
            if let Some(known) = last
                && std::ptr::eq(&known.nodes[..], &self.nodes[..])
                && known.material == *m
                && known.bounds == bounds
                && known.texture.as_ref().map(Arc::as_ptr) == self.texture.as_ref().map(Arc::as_ptr)
            {
                return known.average;
            }
            // SAFETY: el objeto está vivo durante la llamada.
            let mut average = unsafe { shader::average(&self.look(), bounds[0].to_array(), bounds[1].to_array(), plain) };
            if !self.is_linked(0) {
                average.color = plain.color;
            }
            *last = Some(Known { nodes: self.nodes.clone(), material: *m, texture: self.texture.clone(), bounds, average });
            average
        })
    }
}
