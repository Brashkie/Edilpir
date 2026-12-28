<img src="docs/imagenes/logo.png" alt="Edilpir logo: an E made of three feathers" width="128">

# Edilpir

Native 3D creation that doesn't need a graphics card. *Create without limits.*

Version 0.2, in development: a scene and mesh editor with CPU rendering, built from scratch with no external libraries. The vision and the roadmap are in [docs/EDILPIR.md](docs/EDILPIR.md) (in Spanish).

![Live render inside the editor](docs/imagenes/render.png)

The interface is currently in Spanish only. In this document, the names of buttons and panels appear as they do on screen, with their meaning in parentheses where it isn't obvious.

## Building

You need a recent Rust and Zig 0.14 in your `PATH` (or its path in the `ZIG` variable). The editor runs on Windows; on other systems, only the command line works for now.

```
cargo run --release --bin edilpir                      # sample scene
cargo run --release --bin edilpir -- scene.edil        # open a project or a .glb, .gltf or .obj model
```

You can also drag files onto the window: `.edil` projects; `.glb`, `.gltf` or `.obj` models, which are added to the scene; and, with objects selected, `.png` or `.jpg` images.

## The window

![The window, with an object selected and the arrows that move it](docs/imagenes/editor.png)

- **Top**: the menus, which show the shortcut for each action, and the current mode: object, edit, sculpt or skeleton. On the right: undo, redo, animation, denoise and live render.
- **Left**: the tools for the current mode. Hover over one to see what it does and its key.
- **Viewport**: the arrows, rings or cubes of the selection. Drag them to move, rotate or scale along one axis, or drag the center (or the outer ring) to do it freely. Drag the axis ball in the corner to orbit the view; click one of its tips to look straight down that axis.
- **Right**: the objects in the scene and the properties of the selected one, in collapsible sections. The eye hides an object, in the render too. Double-click to rename. Drag the edges of the panel and of the list to resize them.
- **Bottom**: what each key does right now.

If you can't remember where something is, press F3 and type its name.

## Controls

| Control | Action |
|---|---|
| Click | Select; with Shift, add or remove |
| Ctrl + drag, or C and drag | Box-select what is visible; with Shift, add |
| A | Select all or none |
| Drag (left or middle button) | Orbit the view |
| Right-click | Menu for whatever is under the pointer |
| Right-drag, or Shift + drag | Pan the view |
| Numpad 1, 3, 7 | Front, right and top view; with Ctrl, the opposite one |
| Wheel | Zoom |
| F or Home | Frame the selection or the whole scene |
| G, R, S | Move, rotate, scale |
| X, Y, Z while transforming | Constrain to an axis |
| Digits while transforming | Exact value: distance, degrees or factor. For example, G X 2.5 Enter |
| Click or Enter / right-click or Esc | Confirm / cancel |
| F3 | Search for an action by name |
| Shift + A | Add an object |
| F2 | Rename |
| Shift + H / Ctrl + H | Hide the selection / show everything |
| Shift + D | Duplicate |
| X or Del | Delete |
| Tab | Enter or leave edit mode for the selected object |
| E | Enter or leave sculpt mode |
| H | Enter or leave skeleton mode |
| I | Insert an animation key for the selection or, with nothing selected, for the camera |
| Space | Play or stop the animation |
| Left and right arrows | Previous or next frame |
| V | Live render |
| F12 | Export the view as PNG |
| Ctrl + Z / Ctrl + Y | Undo / redo |
| Ctrl + N, O, S | New, open, save (with Shift, save as) |

With several objects selected, transformations happen around their center. The right panel shows the last one selected.

To change a value in the panel, drag on it (with Shift, more slowly) or click it and type. Tab moves to the next one.

![Searching for an action with F3](docs/imagenes/buscador.png)

### Edit mode

![Edit mode, with an extruded face](docs/imagenes/edicion.png)

Here G, R, S and the digits transform the selected elements. Box selection, undo, the view and the axes work the same way.

| Control | Action |
|---|---|
| 1, 2, 3 | Select vertices, edges or faces |
| Shift + click | Add to or remove from the selection |
| A | Select all or none |
| E | Extrude. Faces move along their normal; boundary edges move freely |
| I | Inset a face inside each selected face |
| B | Bevel edges. The wheel changes the number of segments, up to 16, to round them |
| K | Loop cut through the selected edge |
| L | Knife: two clicks cut in a straight line and snap to vertices. T also cuts what is hidden |
| F | Create a face from the selected vertices |
| M | Merge the selected vertices at their center |
| X or Del | Delete the selected faces, or those touching the selection |

### Sculpt mode

![Sculpt mode: a horned head made from a sphere](docs/imagenes/escultura.png)

Dragging on the object sculpts it; dragging outside it orbits the view, as does the middle button. Each stroke is a single undo step.

| Control | Action |
|---|---|
| 1 to 5 | Inflate, smooth, grab, flatten, pinch |
| D | Turn dynamic detail on or off |
| Ctrl | Invert: push in or spread apart |
| Shift | Smooth, whatever the brush |
| Shift + wheel | Brush size |
| Esc during a stroke | Cancel it |

Size, strength and X symmetry are on the **Pincel** (brush) page of the panel. Brushes normally only move existing vertices; **Más detalle** (more detail) subdivides the whole mesh.

With **Detalle dinámico** (dynamic detail), brushes create the triangles they need as they go, so you can start from a plain cube. **Detalle** (detail) is the target triangle size in pixels: the closer you zoom in, the finer you sculpt. **Unir lo pequeño** (merge small triangles) also simplifies areas that have more triangles than they need. **Arrastrar** (grab) then stretches the surface, which is how you pull out horns or arms. In exchange, the object's polygons become triangles.

### Skeleton mode

![Skeleton mode: a body bent by four bones](docs/imagenes/esqueleto.png)

Places bones inside the selected object and bends it with them. The mesh is distributed among the bones automatically.

1. With **Crear** (create), click on the mesh where a bone starts and again where it ends. Each point lands halfway through the thickness. Further clicks extend the chain.
2. To add a branch, click an existing joint and continue from there. With **Simetría en X** (X symmetry), the other arm or leg is created at the same time.
3. Switch to **Posar** (pose) and drag a joint: the arm or leg follows it. **Huesos que se doblan** (bones that bend) sets how many bones take part.
4. If a part moves with the wrong bone, switch to **Pesos** (weights), click a joint to choose the bone, and paint on the mesh.

In **Pesos**, the color shows how much the chosen bone moves each part: blue, not at all; red, completely. The object is shown at rest and without modifiers; press 2 to try out the result. Brush size, strength and symmetry are in the panel. **Reparto automático** (automatic weights) discards what you painted.

| Control | Action |
|---|---|
| 1, 2, 3 | Create bones, pose, paint weights |
| Drag, when painting weights | Add, subtract or even out, depending on the brush |
| Ctrl, Shift, when painting weights | Subtract, even out |
| Shift + wheel, when painting weights | Brush size |
| I | Insert a key for the pose at the current frame |
| R | Return to the rest pose |
| X or Del | Delete the chosen bone and its descendants |
| Esc | Start another chain, or leave |
| H or Tab | Leave |

You can type the exact rotation of each bone in the panel. Keys are moved on the timeline, and their curves are edited like those of any object. Edit and sculpt modes show the object at rest.

## Animation

The **Animación** button, at the top right, shows the timeline.

1. Select an object and press I to fix it at the current frame.
2. Go to another frame by clicking or dragging on the ruler.
3. Move, rotate or scale the object: once it is animated, every change inserts a key.

With nothing selected, the keys belong to the camera. Drag the diamonds to change their timing. **Suave** (smooth), **Lineal** (linear) and **Salto** (step) set how one key leads to the next.

**Curvas** (curves) shows each value over time:

- Click a key to select it; drag it to change its value and its timing. With Shift, only the value.
- The two handles of a smooth key change the slope going in and coming out. With Shift only one of them moves, leaving a sharp corner.
- **Pendiente automática** (automatic slope) restores the original slope. Type the exact value in the field next to it.

The wheel zooms the timeline; with Shift, it scrolls it.

**Exportar secuencia** (export sequence) saves one image per frame, at render quality, in a new folder. You can keep working in the meantime; Esc cancels it.

Rotating with R takes the shortest way to the new orientation. For full turns, type the degrees in the panel, for example 720.

## Physics

The **Física** (physics) page of the panel sets what the selected object does in the simulation:

- **Tela** (cloth): hangs, folds, and collides with other objects and with itself. It needs plenty of vertices to fold well; a few thousand is a good amount.
- **Rígido** (rigid): falls and collides without deforming.
- **Fijo** (fixed): the others collide with it. It can be animated with keys, in which case it pushes them.

Press Space to see it. It is computed in the background, always starting at frame 0, and playback waits when it has to. The document doesn't change: you only see where everything would be. If you change something that affects the simulation, it is computed again.

Pin a cloth with **Por arriba** (from the top) or, coming from edit mode, with the chosen vertices and **Selección** (selection). Pinned points are shown in red and follow the object if it has keys. **Aire dentro** (air inside) inflates a closed mesh: at 1 it keeps its volume.

When you like the result, **Convertir en claves** (convert to keys) transfers the movement of a rigid object to the timeline, and **Dejar la malla como se ve** (keep the mesh as shown) turns the cloth, at that frame, into a normal mesh. Both can be undone.

Gravity and wind are on the **Mundo** (world) page. **Exportar secuencia** includes the simulation.

## Materials

The **Material** page of the right panel controls color, metal, roughness, emission and glass, including its index of refraction. The color can carry a checker pattern, noise, or a PNG or JPEG image, tiled according to **Repeticiones** (repeats). If an image is already set, pressing **Imagen** (image) again replaces it. Images are stored inside the project.

**Colocar** (placement) sets where the pattern falls:

- **Por ejes** (by axes) projects it from the three axes, with no preparation needed.
- **Por UV** (by UV) follows the coordinates of each face. The buttons that appear below lay them out again: as a box, in non-overlapping pieces, as a cylinder or as a sphere.

Patterns and images are also visible in the working view; glass and real lighting appear only in the render (V).

**Mapas** (maps) loads images that change something other than the color:

- **Relieve** (relief) simulates bumps and cracks. It accepts a normal map or a grayscale image where lighter means higher. **Fuerza del relieve** (relief strength) adjusts it; negative values push it in.
- **Rugosidad** (roughness) and **Metal** multiply the slider's value, which is set to 1 when they are loaded. Lighter means rougher or more metallic.

Maps are placed the same way as the pattern and are only visible in the render.

Any object with emission is a lamp. The smaller it is, the more emission it needs to give the same light.

## UV coordinates

In edit mode, the first page of the panel is **UV**. It shows the image with the selected faces on top, or all of them if none is selected.

- Dragging on the image moves the faces, and the wheel resizes them. With Shift, dragging is slower.
- Type the exact position, size and rotation below.
- **Desde la vista** (from the view) places the image on the faces just as you see them at that moment.
- **Encajar** (fit) makes them fill the image without distortion.

Extruding, beveling, cutting and the other operations preserve UVs and create them for new faces.

## Sky

On the **Mundo** (world) page, **Atmósfera** (atmosphere) computes the color of the sky and the sun from the sun's height: blue at midday and reddish at sunset. **Bruma** (haze) adds particles to the air. **Liso** (plain) is a gradient that doesn't depend on the sun. The sky is only visible in the render.

## Exchanging files with other programs

**Exportar modelo** (export model) saves the scene as `.glb` (glTF 2) or `.obj` with its materials and images. **Abrir** (open), or dragging the file onto the window, imports both, as well as `.gltf`.

- What carries over: geometry with modifiers applied; UVs; color, relief, roughness and metal images; and, from the material, color, metal, roughness, emission, glass and refraction.
- `.glb` keeps the position, rotation and scale of each object, but its faces are triangles. `.obj` keeps the polygons, but with positions already applied.
- `.glb` also carries the movement of objects, but not that of the camera. Bones and their poses are exported if the object has no active modifiers; if it does, it is exported static, in its current pose. Importing reads the first animation in the file and the skeletons, with their weights, poses and keys.
- Checker and noise patterns are exported as a single average color.

## Modifiers

The **Modificadores** (modifiers) page changes the result without touching the mesh, and can be adjusted or removed at any time:

- **Espejo** (mirror) across X, Y or Z: keeps the positive half (or the negative one, if there is no other) and joins it to its reflection.
- **Suavizado** (smoothing), up to 3 levels.
- **Repetición** (array), up to 50 copies, spaced by the distance you set.

They are applied in that order. In edit mode you work on the original mesh, and the result updates immediately. **Aplicar a la malla** (apply to mesh) turns it into editable geometry.

## Command line

```
cargo run --release --bin edilpir-cli -- render output.png [file] [samples]
cargo run --release --bin edilpir-cli -- animate name scene.edil [samples]
cargo run --release --bin edilpir-cli -- convert input.edil output.glb
cargo run --release --bin edilpir-cli -- bench [file]
cargo run --release --bin edilpir-cli -- bench-render [file]
cargo run --release --bin edilpir-stress -- [objetos | malla | pesos | caos | archivos] [seconds] [seed]
```

The stress tests cover objects, meshes, weights, random input and damaged files, in that order. Each benchmark takes about 30 seconds. Close other programs to get reliable figures.

## Development

```
cargo test --workspace
cargo clippy --workspace --all-targets
```

## Current limitations

- Edit mode supports meshes of up to 300,000 faces.
- Sculpting is fluid with hundreds of thousands of triangles. With a million, it runs at 30 to 45 frames per second, with dynamic detail too.
- The position, rotation and scale of objects, the camera and bones can be animated; materials cannot.
- With automatic weights, small dents may appear at armpits and groins; painting weights fixes them. Very large rotations make the joint narrower.
- A skeleton can have up to 255 bones and belongs to a single object. If several objects share one in a glTF file, each gets its own copy.
- Bones only rotate. If a glTF file also moves or resizes them, the rotation is imported and a warning is shown.
- Animation is exported as separate images, not as video.
- Physics uses every thread. On an i5-10400, a cloth with 10,000 vertices takes 12 to 14 ms per frame, and 200 colliding boxes take 12 to 19 ms.
- Cloth collides at its vertices: a spike finer than the mesh can poke through between them. Very fast collisions between cloths can pass through.
- The simulation itself isn't saved in the file, only its settings; it is computed again when you open it. Models are exported as they are at the start, except for anything converted to keys or to a mesh.
- Computed frames can take up to 1 GB. If they don't fit, the simulation stops and says so.
- A rigid object or an unpinned cloth ignores its keys: it starts from where it is at frame 0.
- If several objects are selected, the panel only changes the last one.
- Box selection doesn't select what is covered.
- Emitters with more than 20,000 triangles do give light, but with more noise.
- With active modifiers, faces selected in edit mode are only marked by their edges.
- The result of the modifiers can't exceed 4 million triangles.
- Very rough metals look somewhat dark, because bounces between microfacets aren't simulated.
- Cameras, lights, morph targets and compressed meshes are not read from glTF. Emission and ambient occlusion images are ignored. Files that require an unknown extension are rejected with a message.
- When an image is placed by axes on a curved surface, the seam between projections becomes jagged if it is converted to UV or exported.
- Images must be non-interlaced PNG, or 8-bit grayscale or RGB JPEG (not CMYK), of up to 16 million pixels. Transparency and the orientation recorded by some cameras are ignored.
- Glass doesn't focus light (no caustics): its shadow is straight and tinted.
- The knife must cut across faces from side to side; it can't end in the middle of one.
- When an object is scaled differently on each axis, bones deform it incorrectly. To stretch an object before adding bones, scale its mesh in edit mode.

## License

Copyright (C) 2026 Brashkie

Edilpir is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See [LICENSE](LICENSE) for the full text.
