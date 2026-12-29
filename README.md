<div align="center">

<img src="docs/imagenes/logo.png" alt="Edilpir logo: an E made of three feathers" width="120">

# Edilpir

**Create without limits.**

3D modeling, sculpting, animation, physics and realistic rendering<br>in one small program that doesn't need a graphics card.

[Get started](#get-started) · [User guide](docs/GUIDE.md) · [Performance](#performance) · [Roadmap](#status-and-roadmap) · [License](#license)

<img src="docs/imagenes/portada.png" alt="Drilled block lit from inside, twisted tower, gold and glass spheres, a metal ring and blue cubes at sunset" width="100%">

<sub>Rendered with Edilpir at 1920×860 in about two minutes, using only the processor.</sub>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/imagenes/cifras-oscuro.svg">
  <img src="docs/imagenes/cifras-claro.svg" alt="2.8 MB program, 29 MB of RAM to open and edit, 0.1 seconds from launch to window, 0 external libraries" width="100%">
</picture>

</div>

## Why Edilpir

Most 3D software expects a powerful graphics card. Edilpir is designed for the computer you already have.

- **Runs on modest hardware.** Everything is computed by the processor, using all its cores. An office PC with integrated graphics is enough.
- **Light.** One 2.8 MB file, with nothing to install. It uses 29 MB of RAM with the sample scene open and practically no processor time when idle.
- **Complete in one place.** Model, sculpt, pose, simulate, animate and render without switching programs.
- **Its own work, end to end.** The renderer, the physics, the interface, the icons and the file readers are all written from scratch.
- **Free.** Open source under the GPL.

## See it in action

<table>
<tr>
<td width="50%"><img src="docs/imagenes/render.png" alt="Realistic render updating inside the editor"><br><b>Live render</b><br>Press V and keep working: light, glass and reflections update as you edit.</td>
<td width="50%"><img src="docs/imagenes/editor.png" alt="The editor with a drilled block selected"><br><b>Direct tools</b><br>Drag the arrows, or type the exact value.</td>
</tr>
<tr>
<td><img src="docs/imagenes/edicion.png" alt="A cube with an extruded face in edit mode"><br><b>Modeling</b><br>Extrude, inset, bevel, loop cut and knife, on up to a million faces.</td>
<td><img src="docs/imagenes/solidos.png" alt="A drilled block, a twisted tower and a ring of cubes"><br><b>Solids and modifiers</b><br>Join and subtract bodies; round, twist, mirror and repeat without losing the original.</td>
</tr>
<tr>
<td><img src="docs/imagenes/escultura.png" alt="A horned head sculpted from a sphere"><br><b>Sculpting</b><br>Detail appears under the brush, only where you need it.</td>
<td><img src="docs/imagenes/esqueleto.png" alt="A body bent by four bones"><br><b>Skeletons</b><br>Click to place bones, drag to pose. Weights are automatic, and you can paint over them.</td>
</tr>
<tr>
<td><img src="docs/imagenes/tela.png" alt="Animation: a cloth falls over a golden ring"><br><b>Physics</b><br>Cloth, rigid bodies, wind and moving obstacles. This animation was simulated and rendered in Edilpir.</td>
<td><img src="docs/imagenes/cuatro-vistas.png" alt="Top, front, right and perspective views at once"><br><b>Four views</b><br>Press Q to work from every side at once.</td>
</tr>
</table>

## Features

| Area | What you can do |
|---|---|
| **Modeling** | Vertices, edges and faces; extrude, inset, bevel, loop cut, knife; join, subtract and intersect solids, for good or keeping every piece movable |
| **Modifiers** | Mirror, round corners, smooth, thickness, twist, taper and bend, noise relief, array, ring |
| **Sculpting** | Inflate, smooth, grab, flatten, pinch, add layers and carve creases, with symmetry and dynamic detail |
| **Animation** | Keys for objects, camera and bones; editable curves; export as an image sequence |
| **Physics** | Cloth that collides with itself, rigid bodies, animated obstacles, gravity and wind |
| **Materials** | Color, metal, roughness, glass, emission; images, relief, roughness and metal maps; nodes, with ready-made wood, marble, rust, brick, stone and leather; UV editor |
| **Rendering** | Path tracing with area lights, a physically based sky and noise removal |
| **Working comfort** | Undo history of 200 steps, search for any action with F3, exact values everywhere |

**File formats**

| | Open | Save |
|---|:---:|:---:|
| `.edil` project | ✓ | ✓ |
| `.glb` (glTF 2.0) | ✓ | ✓ |
| `.gltf` | ✓ | |
| `.obj` with materials | ✓ | ✓ |
| `.png` image | ✓ | ✓ |
| `.jpg` image | ✓ | |

## Performance

All figures were measured on a 2020 mid-range PC: Intel Core i5-10400 (6 cores), 16 GB of RAM, integrated graphics, Windows 11.

### Memory

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/imagenes/memoria-oscuro.svg">
  <img src="docs/imagenes/memoria-claro.svg" alt="Bar chart of memory use while editing and while rendering; the figures are in the table below" width="100%">
</picture>

<details>
<summary>The same figures as a table</summary>

| Open scene | Editing | Live render on |
|---|---:|---:|
| Sample scene, 46,000 triangles | 29 MB | 113 MB |
| 100,000 triangles | 35 MB | 122 MB |
| 1 million triangles | 80 MB | 225 MB |
| 4 million triangles | 200 MB | 539 MB |

Physical memory (working set) of the real window at 1440×900, with a single object in the last three rows. Editing: 3 seconds after opening. Live render: 5 seconds after pressing V.

</details>

The undo history can add up to 512 MB in long sessions with large meshes, and a computed physics simulation up to 1 GB. Steps share whatever didn't change, so 200 brush strokes on a million triangles take about 170 MB.

### Speed

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/imagenes/tiempos-oscuro.svg">
  <img src="docs/imagenes/tiempos-claro.svg" alt="Bar chart of time per frame for seven tasks; the figures are in the table below" width="100%">
</picture>

<details>
<summary>The same figures as a table, and more</summary>

| While you work | Time per frame |
|---|---:|
| Draw 1 million triangles at 1080p | 10 ms |
| Sculpt a mesh of 1 million triangles | 15 ms |
| Pose 20 bones on 1 million triangles | 19 ms |
| Move one object among 50,000 | 20 ms |
| Move 245,000 selected faces | 33 ms |
| Paint weights on 1 million triangles | 35 ms |
| Inset 245,000 selected faces | 101 ms |

| One-off tasks | Time |
|---|---:|
| Start the program | About 0.1 s; 0.4 s the first time |
| Open a project with 1 million triangles | 0.12 s |
| Join two solids of 245,000 faces each | 0.16 s |
| Open an `.obj` with 500,000 faces | 0.08 s |
| Prepare 1 million triangles for rendering | 0.10 s |

The renderer traces about 34 million light paths per second. Results vary by up to 15 % between runs.

</details>

You can repeat the measurements on your computer with the [benchmarks](docs/GUIDE.md#command-line).

## Get started

**You need**

- 64-bit Windows; Edilpir is developed and tested on Windows 11. On other systems, only the command line works for now.
- Any 64-bit Intel or AMD processor. If it supports AVX2, Edilpir uses it automatically.
- No graphics card.

There is no installer yet, so you build it yourself. With a recent Rust and Zig 0.14 in your `PATH` (or its path in the `ZIG` variable):

```
git clone https://github.com/Brashkie/Edilpir.git
cd Edilpir
cargo run --release --bin edilpir
```

To open a project or a model directly, add its path:

```
cargo run --release --bin edilpir -- scene.edil
```

You can also drag projects, models and images onto the window.

**First steps**

| Key | Action |
|---|---|
| Drag, wheel | Orbit and zoom |
| Shift + A | Add an object |
| G, R, S | Move, rotate, scale |
| Tab, E, H | Edit mode, sculpt mode, skeleton mode |
| V | Live render |
| F3 | Search for any action by name |

The [user guide](docs/GUIDE.md) covers everything else. The interface is currently in Spanish only; the guide gives the meaning of each button in English.

## Status and roadmap

Version 0.2, in development. It already covers the whole path from an empty scene to a rendered animation, but expect rough edges.

- [x] Modeling, non-destructive solids and modifiers
- [x] Sculpting with dynamic detail
- [x] Materials, material nodes, UVs, sky and path tracing
- [x] Animation, skeletons and physics
- [x] glTF and OBJ exchange
- [ ] Window on Linux
- [ ] Hair and particles

Known gaps are listed in [current limitations](docs/GUIDE.md#current-limitations). The full plan and the design decisions are in the [master document](docs/EDILPIR.md) (in Spanish).

## Development

```
cargo test --workspace
cargo clippy --workspace --all-targets
```

`tools/revisor.pas` checks and summarizes `.edil` files without sharing any code with the editor. It is optional and needs Free Pascal 3.2:

```
fpc -O3 tools/revisor.pas
tools/revisor scene.edil
```

If Free Pascal is installed in its usual folder, or `EDILPIR_FPC` holds the path of its compiler, `edilpir-stress archivos` also compares the two readers.

`tools/cielo.f90` is a slow, double-precision version of the sky, written separately. `edilpir-stress cielo` compiles it and measures how far the editor's sky is from it. It needs a 64-bit gfortran, found through `EDILPIR_FORTRAN` or in the usual MSYS2 folder. `tools/metal.f90` and `tools/vidrio.f90` compute the tables that keep rough metals and frosted glass from losing light. Neither is needed to build Edilpir.

## License

Copyright (C) 2026 Brashkie

Edilpir is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See [LICENSE](LICENSE) for the full text.
