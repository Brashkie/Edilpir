<div align="center">

<img src="docs/imagenes/logo.png" alt="Edilpir logo: an E made of three feathers" width="120">

# Edilpir

**Create without limits.**

3D modeling, sculpting, animation, physics and realistic rendering<br>in one small program that doesn't need a graphics card.

[Get started](#get-started) · [User guide](docs/GUIDE.md) · [Performance](#performance) · [Roadmap](#status-and-roadmap) · [License](#license)

<img src="docs/imagenes/video-portada.gif" alt="Video: the word EDILPIR in orange letters over a rippling sea of 3,750 blue cubes, circled by chrome balls" width="100%">

<sub>3,750 cubes, one text and one camera move. Modeled, animated, rendered and saved as this video by Edilpir, using only the processor.</sub>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/imagenes/cifras-oscuro.svg">
  <img src="docs/imagenes/cifras-claro.svg" alt="8.6 MB program, 41 MB of RAM to open and edit, 0.1 seconds from launch to window, 0 external libraries" width="100%">
</picture>

</div>

## From an empty scene to this, in 20 seconds

<img src="docs/imagenes/video-editor.gif" alt="Video of the editor: a cube is repeated 400 times in a wave, turned into a helix and back, a 3D text is typed, colored and rendered live" width="100%">

Add a cube, repeat it in a wave, type a text, press V. Everything stays editable.

## Why Edilpir

Most 3D software expects a powerful graphics card. Edilpir is designed for the computer you already have.

- **Runs on modest hardware.** Everything is computed by the processor, using all its cores. An office PC with integrated graphics is enough.
- **Light.** One 8.6 MB file, with nothing to install. It uses 41 MB of RAM with the sample scene open and practically no processor time when idle.
- **Complete in one place.** Model, sculpt, pose, simulate, animate and render without switching programs.
- **Its own work, end to end.** The renderer, the physics, the interface, the icons, the file readers and even the video encoder are written from scratch.
- **Free.** Open source under the GPL.

## See it in action

<table>
<tr>
<td width="50%"><img src="docs/imagenes/render.png" alt="Realistic render updating inside the editor"><br><b>Live render</b><br>Press V and keep working: light, glass and reflections update as you edit.</td>
<td width="50%"><img src="docs/imagenes/editor.png" alt="The editor with an orange ring selected"><br><b>Direct tools</b><br>Drag the arrows, or type the exact value.</td>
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
<td><img src="docs/imagenes/video-fisica.gif" alt="Video: a red cloth falls over a chrome ball, and colored cubes, balls and rings drop onto it"><br><b>Physics</b><br>Cloth, rigid bodies, wind and moving obstacles. Simulated, rendered and saved as video in Edilpir.</td>
<td><img src="docs/imagenes/cuatro-vistas.png" alt="Top, front, right and perspective views at once"><br><b>Four views</b><br>Press Q to work from every side at once.</td>
</tr>
<tr>
<td><img src="docs/imagenes/video-muro.gif" alt="Video: a chrome ball flies through a brick wall, which breaks apart around the hole"><br><b>Break anything</b><br>Turn a solid into bricks, chunks or splinters that hold until something hits them.</td>
<td><img src="docs/imagenes/curvas.png" alt="An orange tube, a white vase, a golden star and a blue ribbon, with the background slightly out of focus"><br><b>Curves and camera focus</b><br>Tubes, ribbons, vases and signs from a few points you drag, seen through a lens that blurs the distance.</td>
</tr>
<tr>
<td><img src="docs/imagenes/nodos.png" alt="Node panel that builds a worn paint material on a sphere"><br><b>Material nodes</b><br>Build wood, marble or worn paint by connecting boxes. Six recipes to start from.</td>
<td><img src="docs/imagenes/cortes.png" alt="A solid with cuts that can still be moved"><br><b>Movable cuts</b><br>Drag a hole after making it; the solid updates as you move.</td>
</tr>
<tr>
<td><img src="docs/imagenes/pelo.png" alt="Three balls with straight hair, curls and hedgehog spines"><br><b>Hair</b><br>Fur, curls or spines on any object, with weight, clumps and color from root to tip. It swings when the object moves.</td>
<td><img src="docs/imagenes/peinado.png" alt="A ball of fur with a parting made with the brush"><br><b>Combing</b><br>Comb, cut, lengthen and lift hair with a brush, on both sides at once.</td>
</tr>
<tr>
<td><img src="docs/imagenes/particulas.png" alt="A campfire with sparks, confetti and dice"><br><b>Particles</b><br>Fire, smoke, rain, snow or copies of any object. Jump to any frame with nothing to compute first.</td>
<td><img src="docs/imagenes/choques.png" alt="Snow resting on a cube and a ring, next to a ball of fur in the wind"><br><b>Collisions and wind</b><br>Particles land on your objects, even moving ones, and hair bends with the wind.</td>
</tr>
<tr>
<td><img src="docs/imagenes/video-agua.gif" alt="Video: a block of water collapses into a glass tank and lifts an orange cube, a yellow ball and a green cube"><br><b>Liquids</b><br>Water, honey or a running tap. It fills what holds it and floats what is lighter.</td>
<td><img src="docs/imagenes/sonido.png" alt="The timeline with two sounds drawn as waves, one of them selected"><br><b>Sound</b><br>Drop a recording on the timeline, trim it, fade it, and export the video with it.</td>
</tr>
<tr>
<td><img src="docs/imagenes/video-clones.gif" alt="Video: hundreds of blue and orange cubes rain on three chrome rings that rise and fall, bounce and pile up on the floor"><br><b>Clones that collide</b><br>Repeat one cube 576 times, press Space, and each copy falls, bounces and piles up on its own.</td>
<td><img src="docs/imagenes/video-lona.gif" alt="Video: a block of water drops onto an orange canvas held by four posts, which sags, splashes and holds the water with a yellow cube floating in it"><br><b>Water meets cloth</b><br>A canvas sags under the water it holds, and a sheet dropped on a pool floats and drifts with it.</td>
</tr>
<tr>
<td><img src="docs/imagenes/video-montaje.gif" alt="Video: a title and a logo appear over cubes falling through a chrome ring, with a second view in a corner and a fade to black"><br><b>Titles and video editing</b><br>Put images, videos, titles and fades over the scene, and export the finished clip.</td>
<td><img src="docs/imagenes/composicion.png" alt="The editor with the compositing nodes open: the scene, rendered live, has been turned into a night shot with a glowing lamp"><br><b>Compositing nodes</b><br>Change the finished image by connecting boxes. The render doesn't start over.</td>
</tr>
<tr>
<td><img src="docs/imagenes/aspectos.png" alt="The same render six times: as it is, and as film, night, comic, fog and old photograph"><br><b>One render, many looks</b><br>Film, night, comic, fog or an old photograph, one click each, and every value can be changed.</td>
<td><img src="docs/imagenes/vista-materiales.png" alt="The material view: a chrome ball, a glass ball and a lamp on a wooden floor, with reflections and shadows"><br><b>Material view</b><br>Reflections, glass, shadows and lamps while you work, without waiting for a render.</td>
</tr>
<tr>
<td><img src="docs/imagenes/biblioteca.png" alt="The light theme with the library of materials open"><br><b>Library and themes</b><br>Drag a material onto an object or a shape onto the floor. Three dark themes and a light one.</td>
<td><img src="docs/imagenes/video-juego.gif" alt="Video: a small white robot walks, pushes balls, knocks crates over, walks up a ramp and picks up coins"><br><b>Press F5 and play</b><br>Walk around what you build. Turn objects into coins, platforms or dangers with one click each, and export the game as one program.</td>
</tr>
<tr>
<td><img src="docs/imagenes/comportamientos.png" alt="The node panel under the game scene: a ball chases the player when it sees them, and sends them back to the start on touch"><br><b>Behaviors without programming</b><br>Connect "when this happens" to "do that". Six ready-made ones: enemy, door, lift, lamp, coin and shooter.</td>
<td><img src="docs/imagenes/codigo.png" alt="The code panel open under the game scene, with a script in C"><br><b>Program anything else</b><br>Give an object a script, press F5 and it runs. Errors point at their line, and a script that fails never takes your scene with it.</td>
</tr>
<tr>
<td><img src="docs/imagenes/buscador.png" alt="Search box with matching actions"><br><b>Find any action</b><br>Press F3 and type what you want to do.</td>
<td><img src="docs/imagenes/inicio.png" alt="The start screen, with eight kinds of scene and the last projects"><br><b>Start with something</b><br>A studio, a ball of clay, a video timeline or a small game that already works.</td>
</tr>
<tr>
<td><img src="docs/imagenes/formas.png" alt="A capsule, a metal spring, a gear, a hollow tube, a staircase and a green hill in the material view"><br><b>Shapes to start from</b><br>Capsules, springs, gears, stairs and hills with one click, besides the usual ones.</td>
<td><img src="docs/imagenes/mallas.png" alt="The same solid three times: dense, with forty times fewer triangles, and rebuilt with even squares"><br><b>Lighter and cleaner meshes</b><br>Reduce a million triangles to what you need in under a second, or rebuild a mesh with even squares.</td>
</tr>
<tr>
<td><img src="docs/imagenes/influencia.png" alt="A ring pulled from a single vertex, with a circle that shows how far the pull reaches"><br><b>Soft influence</b><br>Pull one point and the surface follows. The wheel sets how far.</td>
<td><img src="docs/imagenes/bucles.png" alt="A ring in edit mode with a whole loop of edges selected in orange"><br><b>Select the way you model</b><br>Double-click for a loop, Ctrl for a ring; then grow, shrink or invert.</td>
</tr>
<tr>
<td colspan="2"><img src="docs/imagenes/portada.png" alt="Drilled block lit from inside, twisted tower, gold and glass spheres, a metal ring and blue cubes at sunset" width="100%"><br><b>Realistic light</b><br>Area lamps, metal, glass and a physical sky. Rendered at 1920×860 in about two minutes.</td>
</tr>
</table>

## Features

| Area | What you can do |
|---|---|
| **Modeling** | Vertices, edges and faces; loops, rings and soft influence; extrude, inset, bevel, loop cut, bridge, knife; relax, separate and fix face directions; drop objects onto others or wrap one around another; reduce triangles or rebuild the mesh with even squares; join, subtract and intersect solids, for good or keeping every piece movable |
| **Modifiers** | Mirror, round corners, smooth, thickness, twist, taper and bend, noise relief, array, ring |
| **Clones** | Up to 20,000 copies of any object in a grid, a ring, a spiral, along a curve or over another object; step, random, wave, appearance and field effects, all animated without keys; every copy can fall and collide on its own |
| **Curves** | Tubes, ribbons, lathed vases and thick profiles from points you drag; send any object, the camera or a row of clones along them |
| **3D text** | Solid letters from a font in your system, with thickness, bevel and spacing; the text stays editable |
| **Sculpting** | Inflate, smooth, grab, flatten, pinch, scrape, twist, add layers and carve creases, with symmetry and dynamic detail |
| **Animation** | Keys for objects, camera, bones, materials, light and focus; editable curves for all of them; sound you can trim, split and fade on the timeline; export as video with sound (`.mp4` or `.avi`), animated `.gif` or an image sequence |
| **Video editing** | Images, videos, titles and plain colors over the scene: move, trim, split and stack them on the timeline; fades, slow zoom, four blend modes and background removal; keys for position, size, opacity and color, with curves |
| **Compositing** | Nodes that change the whole image after it is computed: blur, glow, star rays, color balance, outlines, mosaic, lens distortion, grain, masks by color, shape, distance or object; any image, video or title as an ingredient; keys for every value; nine ready-made looks |
| **Physics** | Break any solid into bricks, chunks or splinters that hold until something hits them; cloth that collides with itself, rigid bodies, animated obstacles, gravity and wind; liquids of any thickness that pour, fill, splash in the wind, carry floating objects and weigh down cloth |
| **Materials** | Color, metal, roughness, glass, emission; images, relief, roughness and metal maps; nodes, with ready-made wood, marble, rust, brick, stone and leather; UV editor |
| **Hair** | Up to 200,000 hairs per object, on all of it or on chosen faces; weight, clumps, curls, sway and wind, root and tip colors; brushes to comb, cut, lengthen and lift |
| **Particles** | Fire, smoke, sparks, rain, snow, confetti or copies of any object; wind, swirl, bounce, collisions with still or moving objects, glow that lights the scene |
| **Rendering** | Path tracing with area lights, a physically based sky and noise removal that leaves sharp reflections alone; depth of field, and image finish with exposure, contrast, glow and vignette |
| **Working view** | Four ways to see the scene: wireframe, solid, materials (sky, shadows, reflections, glass and relief while you move) and live render |
| **Library** | 45 ready-made materials and basic shapes to drag onto the scene, plus your own materials, kept for every project |
| **Hierarchies** | Groups and parents: children follow in position, rotation and size, and keep their own animation; a tree you rearrange by dragging |
| **Play mode** | Press F5 and walk around your scene with physics running; a character that walks, climbs, swims and stands on cloth; coins, moving platforms, springboards, dangers, water and goals from a panel, without programming; export the game as one program |
| **Behavior nodes** | 27 nodes to say when something happens and what the object does: chase, open, shoot, count, change color, win or start over; no compiler needed |
| **Scripts** | Write what an object does in C, Zig, Fortran or assembly, in a code editor with colors, help and errors at their line; they run in a separate program, so a mistake never closes the editor |
| **Never lose work** | An automatic copy while you work, offered back after an unexpected shutdown; a start screen with your last projects and eight ways to begin |
| **Working comfort** | Undo history of 200 steps, search for any action with F3, exact values everywhere, exact steps with the magnet, four themes and adjustable interface size |

**File formats**

| | Open | Save |
|---|:---:|:---:|
| `.edil` project | ✓ | ✓ |
| `.glb` (glTF 2.0) | ✓ | ✓ |
| `.gltf` | ✓ | |
| `.obj` with materials | ✓ | ✓ |
| `.png` image | ✓ | ✓ |
| `.jpg` image | ✓ | |
| `.wav` sound | ✓ | ✓ |
| `.mp3`, `.flac`, `.m4a`, `.ogg`, `.opus` sound | ✓ | |
| `.mp4`, `.mov`, `.m4v` video | ✓ (H.264, H.265, VP9 and AV1, with sound) | `.mp4` (H.264, with sound) |
| `.webm`, `.mkv` video | ✓ (VP9, AV1, H.264 and H.265, with sound) | |
| `.avi` video | ✓ (Motion JPEG) | ✓ |
| `.gif` video | | ✓ |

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
| Sample scene, 46,000 triangles | 41 MB | 110 MB |
| 100,000 triangles | 47 MB | 121 MB |
| 1 million triangles | 94 MB | 227 MB |
| 4 million triangles | 215 MB | 547 MB |

Physical memory (working set) of the real window at 1440×900, with a single object in the last three rows. Editing: 3 seconds after opening. Live render: 5 seconds after pressing V. The start screen uses 46 MB.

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
| The same in the editor, with corner shading | 23 ms |
| The same with materials, reflections and shadows | 33 ms |
| Play the sample game at 1440 × 900 or 1920 × 1080 | 16 to 20 ms |
| Sculpt a mesh of 1 million triangles | 15 ms |
| Pose 20 bones on 1 million triangles | 14 ms |
| Move one object among 50,000 | 22 ms |
| Paint weights on 1 million triangles | 32 ms |
| Move 245,000 selected faces | 16 ms |
| Move 980,000 selected faces | 38 ms |
| Inset 245,000 selected faces | 60 ms |

| One-off tasks | Time |
|---|---:|
| Start the program | About 0.1 s; 0.4 s the first time |
| Open a project with 1 million triangles | 0.12 s |
| Join two solids of 245,000 faces each | 0.16 s |
| Reduce 1 million triangles to half, or to 1 % | 0.2 to 0.4 s |
| Rebuild a mesh of 1 million triangles with 256 squares along its longest side | 0.2 s |
| Open an `.obj` with 500,000 faces | 0.08 s |
| Prepare 1 million triangles for rendering | 0.10 s |

The renderer traces about 30 million light paths per second. Results vary by up to 15 % between runs.

</details>

You can repeat the measurements on your computer with the [benchmarks](docs/GUIDE.md#command-line).

## Get started

**You need**

- 64-bit Windows; Edilpir is developed and tested on Windows 11.
- Or 64-bit Linux, as an early preview: every version is built and tested automatically on Linux, with the real window open on a virtual display, but nobody has reported using it on a real desktop yet. It needs X11, or Wayland with XWayland, and at least one TrueType font installed. Reports are welcome.
- Any 64-bit Intel or AMD processor. If it supports AVX2, Edilpir uses it automatically.
- No graphics card.

There is no installer yet, so you build it yourself: [BUILDING.txt](docs/BUILDING.txt) has the steps, and they take a few minutes. The result is a single file, `edilpir`, that you can keep anywhere.

Open it with a double click, or with the path of a project or a model:

```
edilpir scene.edil
```

You can also drag projects, models, images, videos and sounds onto the window.

**First steps**

| Key | Action |
|---|---|
| Drag, wheel | Orbit and zoom |
| Shift + A | Add an object |
| G, R, S | Move, rotate, scale |
| Tab, E, H, P | Edit mode, sculpt mode, skeleton mode, combing mode |
| Z | Solid, materials or wireframe view |
| Shift + M | Library of materials and shapes |
| Ctrl + G, Ctrl + P | Group, make children of the last one selected |
| V | Live render |
| W | Ring menu with the tools at the pointer |
| F5 | Walk around the scene and play |
| F3 | Search for any action by name |

The [user guide](docs/GUIDE.md) covers everything else. The interface is currently in Spanish only; the guide gives the meaning of each button in English.

## Status and roadmap

Version 0.2, in development. It already covers the whole path from an empty scene to a rendered animation, but expect rough edges.

- [x] Modeling, non-destructive solids and modifiers
- [x] Sculpting with dynamic detail
- [x] Hair with weight, clumps and curls, and brushes to comb it
- [x] Particles that collide with objects
- [x] Hair that sways and follows the wind
- [x] Materials, material nodes, UVs, sky and path tracing
- [x] Animation, skeletons and physics
- [x] Clones with effects that fall and collide, and 3D text
- [x] Curves, and objects that break into pieces
- [x] Depth of field, image finish and animated materials
- [x] Liquids that carry floating objects and weigh down cloth
- [x] Video export, with sound
- [x] glTF and OBJ exchange
- [x] Window on Linux (early preview)
- [ ] Linux tested on real desktops
- [x] Video editing: clips, titles, fades and blending
- [x] Compositing with nodes, and keys in the video editor
- [x] Compositing with keys, other images and separate objects
- [x] Opening `.mp4` and `.mov` videos
- [x] Exporting to `.mp4`
- [x] Opening H.265 (HEVC) videos, including 10-bit and HDR
- [x] Opening VP9 and 10-bit H.264 videos, and `.webm` and `.mkv` files
- [x] Opus and Vorbis sound, in videos and in `.ogg` and `.opus` files
- [x] Opening AV1 videos, and interlaced ones from older cameras and TV
- [x] Material view, library and themes
- [x] Play mode, with a character that walks and swims, and exported games
- [x] Scripts in C, Zig, Fortran and assembly
- [x] Behaviors with nodes, without programming

Known gaps are listed in [current limitations](docs/GUIDE.md#current-limitations). The full plan and the design decisions are in the [master document](docs/EDILPIR.md) (in Spanish).

## Development

Every push is built and tested on Windows and Linux. On Linux, the tests also open the real window on a virtual display and keep a screenshot of it.

- [BUILDING.txt](docs/BUILDING.txt): how to build and test Edilpir, and the optional checking tools.
- [EDILPIR.md](docs/EDILPIR.md): design decisions and plan, in Spanish.

## License

Copyright (C) 2026 Brashkie

Edilpir is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version.

It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See [LICENSE](LICENSE) for the full text.
