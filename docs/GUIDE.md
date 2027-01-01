# Edilpir user guide

How to use the editor, from the first click to exporting. For what Edilpir is and how to install it, see the [README](../README.md).

The interface is currently in Spanish only. In this guide, the names of buttons and panels appear as they do on screen, with their meaning in parentheses where it isn't obvious.

- [Starting](#starting)
- [The window](#the-window)
- [Controls](#controls)
- [Animation](#animation)
- [Curves](#curves)
- [Sound](#sound)
- [Video editing](#video-editing)
- [Clones](#clones)
- [3D text](#3d-text)
- [Physics](#physics)
- [Materials](#materials)
- [Compositing](#compositing)
- [UV coordinates](#uv-coordinates)
- [Sky](#sky)
- [Camera lens and finish](#camera-lens-and-finish)
- [Exchanging files with other programs](#exchanging-files-with-other-programs)
- [Modifiers](#modifiers)
- [Hair](#hair)
- [Particles](#particles)
- [Play mode](#play-mode)
- [Behavior nodes](#behavior-nodes)
- [Scripts](#scripts)
- [Command line](#command-line)
- [Current limitations](#current-limitations)

## Starting

![The start screen, with new scenes on the left and the last projects on the right](imagenes/inicio.png)

The start screen offers eight beginnings: **General** (a cube in daylight), **Vacía** (empty), **Estudio** (studio: a curved backdrop with three lamps, ready for a product shot), **Escultura** (a ball of clay, already in sculpt mode), **Animación** (with the timeline open), **Montaje de vídeo** (video editing), **Juego** (a small [game](#play-mode) that already works) and **Ejemplo** (the sample scene). On the right are your last projects, with a picture of each one.

Click outside or on **Seguir** (continue) to go straight to the editor. Turn off **Enseñar al empezar** (show on startup) if you don't want to see it, and bring it back with **Archivo > Pantalla de inicio**.

**Automatic copies.** While there are unsaved changes, Edilpir keeps a copy of your work, renewed at most once a minute, without slowing you down. If the program or the computer stops unexpectedly, the start screen offers to **Recuperar** (recover) it or **Descartar** (discard) it. Your own file never changes until you save.

The list, the copies and your preferences are in the `Edilpir` folder inside `%APPDATA%` on Windows, or `~/.config` on Linux. Nothing leaves your computer.

## The window

![The window, with an object selected and the arrows that move it](imagenes/editor.png)

- **Top**: the menus, which show the shortcut for each action, and the current mode: object, edit, sculpt, skeleton or combing. On the right: undo, redo, animation, library, material nodes, four views and denoise.
- **Left**: the tools for the current mode. Hover over one to see what it does and its key.
- **Viewport**: the arrows, rings or cubes of the selection. Drag them to move, rotate or scale along one axis, or drag the center (or the outer ring) to do it freely. Drag the axis ball in the corner to orbit the view; click one of its tips to look straight down that axis. The four buttons in the top corner choose [how the scene is drawn](#view-styles).
- **Right**: the objects in the scene and the properties of the selected one, in collapsible sections. Type in the field at the top of the list to find an object by name. The eye hides an object, in the render too. Double-click to rename. Drag the edges of the panel and of the list to resize them.
- **Bottom**: what each key does right now.

If you can't remember where something is, press F3 and type its name.

### View styles

![The material view: reflections, glass, shadows and a lamp that lights the floor, while you work](imagenes/vista-materiales.png)

The buttons in the top corner of the viewport, or Z to go through the first three:

- **Alambre** (wireframe): only the edges.
- **Sólido** (solid): quick studio lighting with soft shading in corners. It is the best one for modeling.
- **Materiales** (materials): the scene with its sky, sun shadows, reflections, glass, relief, maps and glowing lamps, without waiting for a render. It is an approximation: reflections only show what is already on screen.
- **Render** (V): the real image, computed light path by light path.

When you stop moving, the first three smooth their edges by themselves.

### Library

Shift + M opens the library at the bottom, with 45 ready-made materials (metals, plastics, glass, natural ones and lights), the ones already in the scene, basic shapes, and your own.

- **Click** a material to put it on the selection, or **drag** it onto any object.
- **Click** a shape to add it, or drag it to the place where you want it: it rests on whatever is under the pointer.
- **Míos** (mine) keeps your materials for every project, with their nodes and images. **Guardar el del elegido** adds the one on the selected object, and the bin on each one removes it.

### Preferences

Ctrl + comma opens them: four themes (three dark and one light), the highlight color, the size of the interface from 80 to 150 %, and what the view shows, including the figures of the scene (**Cifras**): objects, vertices, faces and triangles. They are kept for the next time.

You can drag files onto the window: `.edil` projects; `.glb`, `.gltf` or `.obj` models, which are added to the scene; and, with objects selected, `.png` or `.jpg` images.

On Linux, Edilpir draws its own dialogs to open and save. Pick a file with the mouse or the arrow keys, or type its name or a full path; `~` is your home folder. Double-click or press Enter to accept, Ctrl + Up to go to the parent folder and Esc to cancel. **Reemplazar** (replace) appears when the file already exists.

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
| Numpad 5 | Switch between perspective and orthographic |
| Q | Four views at once, or back to one |
| Wheel | Zoom |
| F or Home | Frame the selection or the whole scene |
| G, R, S | Move, rotate, scale |
| X, Y, Z while transforming | Constrain to an axis |
| Ctrl while transforming | Exact steps: 0.25 units, 15 degrees or 0.1 of scale |
| Shift + Tab, or the magnet | Always use exact steps; Ctrl then turns them off |
| Digits while transforming | Exact value: distance, degrees or factor. For example, G X 2.5 Enter |
| Click or Enter / right-click or Esc | Confirm / cancel |
| F3 | Search for an action by name |
| W | Ring menu around the pointer, with what you use most: move toward an option and click |
| F5 | [Play](#play-mode): walk around the scene |
| Shift + A | Add an object: basic shapes, text, curves, and also a capsule, hollow tube, spring, gear, staircase or terrain |
| F2 | Rename |
| Shift + H / Ctrl + H | Hide the selection / show everything |
| Shift + D | Duplicate |
| Ctrl + C / Ctrl + X / Ctrl + V | Copy, cut and paste objects, also between projects and windows |
| Ctrl + G | Group the selection under a new empty object |
| Ctrl + P / Ctrl + Shift + P | Make the selection children of the last one selected / release it |
| End | Drop the selected objects, with their children, onto whatever is below them or the floor |
| Ctrl + A | Apply the scale to the mesh, leaving the object at scale 1 |
| Ctrl + plus / Ctrl + minus | Join the selected objects into the last one, or subtract them from it |
| X or Del | Delete |
| Tab | Enter or leave edit mode for the selected object |
| E | Enter or leave sculpt mode |
| H | Enter or leave skeleton mode |
| P | Enter or leave combing mode |
| I | Insert an animation key for the selection or, with nothing selected, for the camera |
| Space | Play or stop the animation |
| Left and right arrows | Previous or next frame |
| Z | Change how the scene is drawn: solid, materials or wireframe |
| V | Live render |
| N | Material nodes |
| Shift + M | Library of materials and shapes |
| Ctrl + , | Preferences |
| Shift + N | Compositing: nodes over the finished picture |
| F12 | Export the view as PNG |
| Ctrl + Z / Ctrl + Y | Undo / redo |
| Ctrl + N, O, S | New, open, save (with Shift, save as) |

Front, side and top views are orthographic: nothing shrinks with distance, and the grid faces you. Orbiting brings the perspective back, unless you chose orthographic with Numpad 5.

![Front view, orthographic, with the grid facing the viewer](imagenes/ortografica.png)

Press Q for four views: top, front, right and your own. Every tool works in the view under the pointer, outlined in blue, and the change shows in all of them. The three fixed views pan instead of orbiting. The live render, the camera animation and F12 use the top-right view.

![Four views at once while an object is being moved from the top view](imagenes/cuatro-vistas.png)

### Combining objects

![A drilled block, a twisted tower and a ring of rounded cubes](imagenes/solidos.png)

Select two or more solid objects; the last one you select is the one that stays. In the **Objeto** (object) menu, or with a right-click:

- **Unir sólidos** (join) makes one body, with no walls inside.
- **Restar sólidos** (subtract) takes the others away from the last one, as a drill would.
- **Dejar lo común** (intersect) keeps only what all of them share.

The result keeps the name and material of the last object, and it is a normal mesh you can edit. Modifiers are applied first.

#### Without applying the result

![A block with a ball and a tube cutting it, drawn as outlines](imagenes/cortes.png)

The same menu has **Unir**, **Restar** and **Lo común sin aplicar** (join, subtract and intersect without applying). Shift + - subtracts this way.

The first objects become pieces of the last one. You see each piece as an outline, and the result follows as you move, edit or animate it. Click the outline to select a piece.

- An object can have many pieces, and a piece can have its own.
- Deleting a piece removes its effect. Deleting the object turns its pieces back into normal objects.
- Duplicating a piece makes another hole. Duplicating it together with its object makes an independent copy of both.
- On the modifiers page, **Sólidos** changes how a piece acts or releases it (**Soltar**). With the main object selected, **Aplicar los sólidos** makes the result permanent and removes the pieces.
- While you edit, sculpt or pose an object, you see it whole, without the cuts.

Exported models have the result already applied.

### Several objects

With several objects selected, transformations happen around their center. The right panel shows the last one selected, and what you change in it changes in all of them: only that value, so each object keeps everything else as it was. Position, rotation and scale only change in the last one.

#### Groups and hierarchies

An object can depend on another one, its parent, and follow it when it moves, turns, changes size or is animated. A child can still be moved and animated on its own, and have children of its own.

- **Ctrl + G** groups the selection under an empty object, drawn as three small axes.
- **Ctrl + P** makes the selected objects children of the last one selected. **Ctrl + Shift + P** releases them where they are.
- In the list of objects, children appear indented under their parent. The arrow folds them. Drag a row onto another one to make it its child, or onto the empty space below to release it.
- Deleting, duplicating or hiding a parent does the same to what depends on it. **Elegir también los hijos**, in the **Objeto** menu, adds the children to the selection.

To change a value in the panel, drag on it (with Shift, more slowly) or click it and type. Tab moves to the next one.

![Searching for an action with F3](imagenes/buscador.png)

### Edit mode

![Edit mode, with an extruded face](imagenes/edicion.png)

Here G, R, S and the digits transform the selected elements. Box selection, undo, the view and the axes work the same way.

| Control | Action |
|---|---|
| 1, 2, 3 | Select vertices, edges or faces |
| Shift + click | Add to or remove from the selection |
| Double click | Select the whole loop of edges through the pointer; with faces, the strip that crosses the nearest edge. With Ctrl, the ring of parallel edges. With Shift, add it |
| Ctrl + plus / Ctrl + minus | Grow or shrink the selection |
| Ctrl + L / Ctrl + I | Select the whole connected piece / invert the selection |
| A | Select all or none |
| O | Soft influence on or off (see below) |
| E | Extrude. Faces move along their normal; boundary edges move freely |
| I | Inset a face inside each selected face |
| B | Bevel edges. The wheel changes the number of segments, up to 16, to round them |
| K | Loop cut through the selected edge |
| L | Knife: two clicks cut in a straight line and snap to vertices. T also cuts what is hidden |
| F | Create a face from the selected vertices |
| M | Merge the selected vertices at their center |
| J | Bridge: join two borders with a strip of faces. Select the edges of two open borders, or the faces at both ends, which are removed: two opposite faces of a cube make a hole through it |
| T | Relax: even out the selected vertices, or all of them, without shrinking the shape |
| P | Separate the selected faces into another object |
| X or Del | Delete the selected faces, or those touching the selection |

The **Malla** menu and the **Elegir y arreglar** section of the panel have these actions too, and two more: **Dar la vuelta** turns the selected faces around, and **Caras hacia fuera** makes every face look outward, which fixes many imported models.

#### Soft influence

![A ring pulled from a single vertex, with a circle that shows how far the pull reaches](imagenes/influencia.png)

With O on, moving, rotating or scaling also carries the vertices around the selection, less the farther they are. The circle shows how far it reaches: change it with the wheel while you move. It only follows the surface, so moving one finger leaves the next one alone.

### Sculpt mode

![Sculpt mode: a horned head made from a sphere](imagenes/escultura.png)

Dragging on the object sculpts it; dragging outside it orbits the view, as does the middle button. Each stroke is a single undo step.

| Control | Action |
|---|---|
| 1 to 9 | Inflate, smooth, grab, flatten, pinch, layers, crease, scrape, twist |
| D | Turn dynamic detail on or off |
| Ctrl | Invert: push in, spread apart, fill instead of scraping, or twist the other way |
| Shift | Smooth, whatever the brush |
| Shift + wheel | Brush size |
| Esc during a stroke | Cancel it |

Size, strength and X symmetry are on the **Pincel** (brush) page of the panel. Brushes normally only move existing vertices; **Más detalle** (more detail) subdivides the whole mesh.

With **Detalle dinámico** (dynamic detail), brushes create the triangles they need as they go, so you can start from a plain cube. **Detalle** (detail) is the target triangle size in pixels: the closer you zoom in, the finer you sculpt. **Unir lo pequeño** (merge small triangles) also simplifies areas that have more triangles than they need. **Arrastrar** (grab) then stretches the surface, which is how you pull out horns or arms. In exchange, the object's polygons become triangles.

### Skeleton mode

![Skeleton mode: a body bent by four bones](imagenes/esqueleto.png)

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

**Exportar** (export) saves the animation at render quality. The button next to it chooses the format, and the next one the size:

- **Imágenes** (images): one PNG per frame, in a new folder, with a `.wav` next to them if there is sound. Use it to edit the video in another program.
- **Vídeo MP4**: a small file with sound that phones, browsers and video players open. Choose this one to share your animation.
- **Vídeo AVI**: every frame is a complete image. It takes much more space, but you can cut it at any frame.
- **GIF**: plays on any web page. It has no sound and fewer colors, and at more than 50 frames per second it skips some.

**Muestras** (samples) sets the quality of each frame. You can keep working in the meantime; Esc cancels it. A video that is canceled leaves no file.

### Materials, light and camera lens

A material can change over time: its color, metal, roughness, emission and glass. In the **Material** page, open **Animar el material** (animate the material) and press **Clave del material** (material key). From then on, every change you make in that page adds a key at the current frame.

The sun, the sky, the focus and the finish of the image work the same way from the **Mundo y cámara** (world and camera) page: open **Animar luz y cámara** and press **Clave de luz y cámara**. With nothing selected, the timeline shows these keys in the **Mundo** row, where you can drag them.

Their curves are edited with **Curvas**, like those of objects. If the object has both movement and material keys, the **Material** button switches between them; for the camera, the button is **Luz y lente** (light and lens).

**Quitar todas** (remove all) stops the animation and keeps what you see.

Rotating with R takes the shortest way to the new orientation. For full turns, type the degrees in the panel, for example 720.

## Curves

![A tube, a vase, a star and a ribbon made with curves](imagenes/curvas.png)

A curve is a line through a few points that Edilpir turns into a solid. Add one with Shift + A:

| Object | What it makes |
|---|---|
| **Tubo** (tube) | A pipe, a cable or a handle that follows the points; each point can be thicker or thinner |
| **Cinta** (ribbon) | A flat strip, with thickness and turns on itself if you want |
| **Torno** (lathe) | A vase, a bottle or a column: the points draw the profile, which spins around the vertical axis |
| **Perfil con grosor** (thick profile) | A flat outline with thickness and bevel, for logos, signs and plates |

The points appear on the selected curve, in object mode:

- Drag a point to move it. With Shift, it keeps its height.
- Double-click the line to add a point there. With a point selected, E adds another and X removes it.
- **Hace esquina** (is a corner) makes the selected point sharp. **Todo suave** and **Todo esquinas** do it for all of them.

The kind, the thickness, the smoothness and the exact place of each point are on the **Objeto** page, and can be changed at any time. Editing or sculpting the mesh turns the curve into a normal object.

**To move something along a curve**, select it, Shift + click the curve and press **Llevar lo elegido** (carry the selection) in the **Recorrerla** section. With **Llevar la cámara** (carry the camera), the camera travels along it. Both write normal keys, which you can adjust afterwards; if you change the curve, press it again.

## Sound

![Two sounds on the timeline](imagenes/sonido.png)

Drag a `.wav`, `.mp3`, `.flac`, `.m4a`, `.ogg` or `.opus` file onto the window, or use **Archivo > Añadir sonido** (add sound). It starts at the current frame and appears as a wave under the keys, in the **Sonidos** (sounds) row.

- Drag it to change when it starts. Drag its left or right edge to trim it; nothing is lost, and dragging the edge back recovers it.
- Click it to show its settings in place of the key buttons: **Volumen** (volume), from 0 to 4; **Sube en (s)** and **Baja en (s)**, the seconds it takes to fade in and out; **Partir aquí** (split here), which cuts it in two at the current frame; and **Quitar sonido** (remove sound). Click a key or an empty part of the row to go back.

Press Space to hear it with the animation. Sounds are saved inside the project, and videos exported as MP4 or AVI include them.

## Video editing

![A title, a logo and a second video over the scene, with their rows on the timeline](imagenes/montaje.png)

Images, videos, titles and plain colors can go over the scene, in the view and in everything you export. They are in the **Montaje** (editing) rows of the timeline, and the view shows them while the timeline is open.

**To add something** at the current frame:

- **Archivo > Imagen o vídeo al montaje** (image or video): a `.png`, a `.jpg`, or a video in `.mp4`, `.mov`, `.m4v`, `.webm`, `.mkv` or `.avi`. You can also drag the file onto the window; for an image, open the timeline first and select nothing, or it becomes the texture of the selected object. The sound of a video goes to the **Sonidos** row.
- **Archivo > Título al montaje** (title): type the text and press Enter.
- **Archivo > Color al montaje** (color): covers the whole image. A black one with fades makes a fade from black or to black.

**On the timeline**, drag a clip to move it, or its edges to trim it. The upper rows cover the lower ones. Click a clip to see its settings:

| Setting | What it does |
|---|---|
| **Opacidad** (opacity) | From invisible to solid |
| **Tamaño** (size), **X**, **Y** | How large it is and where its center goes, from 0 to 1. At size 1 an image fits the frame; for a title it is the height of the letters |
| **Crece** (grows) | Zooms in slowly while it is seen, or out if it is negative |
| **Quitar fondo** (remove background) | In images and videos, makes the color of the top left corner transparent, and similar ones as you raise it. Transparent `.png` files don't need it |
| **Rojo**, **Verde**, **Azul** (red, green, blue) | The color of a title or a plain color |
| **Aparece en (s)**, **Se va en (s)** | Seconds it takes to fade in and out |
| **Normal** | Click it to change how it blends: **Sumar** (add) for light and fire, **Multiplicar** (multiply) for shadows and paper, **Trama** (screen) for a softer glow. **Solo en nodos** (nodes only) hides it from the image, for clips you only use in [compositing](#separate-objects-and-other-images) |

**To animate a clip**, press **Clave** (key) in its row: it saves its opacity, position, size, background removal and color at the current frame. Go to another frame and change any of them, and another key is added. The keys are the diamonds on the clip: drag one to change its timing. The button next to **Clave** chooses how it reaches the next key: **Suave** (smooth), **Lineal** (steady) or **Salto** (jump). **Curvas** shows each value over time, like those of objects. If you move, trim or split the clip, its keys go with it.

**Escribir** (write) changes the text of a title. **Partir aquí** (split here) cuts the clip in two at the current frame, **Al frente** (to front) puts it above the others and **Quitar** (remove) takes it away.

If a clip covers the whole image, the scene behind it isn't rendered, so those frames export almost instantly. Files are saved inside the project.

## Clones

![The editor: a cube repeated in a wave, and a 3D text](imagenes/video-editor.gif)

Select an object and choose **Objeto > Repetir** (Object > Repeat), or open the clones page in the right panel. Six recipes give you a starting point: **Muro** (wall), **Ola** (wave), **Hélice** (helix), **Nube** (cloud), **Torre** (tower) and **Corro** (circle). Press Space to see them move.

The original stays editable: change its mesh, its material or its modifiers and every copy follows.

| Section | Settings |
|---|---|
| Reparto (layout) | A grid, a ring, a spiral, or over the surface of another object; how many and how far apart. **Otro azar** gives a different random layout. |
| Paso a paso (step) | How much the last copy is rotated and scaled; the others are in between. |
| Al azar (random) | How far each copy moves, turns and shrinks on its own. |
| Onda (wave) | Waves that travel out from the center and raise or resize the copies. |
| Aparición (appearance) | The frames between which the copies pop up, one after another. |
| Campo (field) | Another object that pushes, resizes or turns the copies near it. Animate that object and the effect follows it. |
| Color de las copias (color) | The color of the original, or a blend from the first copy to the last, at random or by distance to the field. |

To line the copies up along a curve, for a fence, a chain or a train, click the curve, then Shift + click the repeated object, and press **Por una curva** (along a curve). **Avanzan (m/s)** makes them travel along it.

To place the copies over another object, or to use one as the field, click that object first, then Shift + click the repeated one, and press **Encima** (on top) or **Usar otro objeto** (use another object).

**Convertir en objetos** (convert to objects) turns up to 2,000 copies into separate objects, which keep their physics. **No repetir** (stop repeating) goes back to one.

## 3D text

Press **Texto** (text) in the tools, or Shift + A. Type the text and press Enter. The settings are on the first page of the panel: size, thickness, spacing, bevel and how smooth the curves are. To change the text, rename the object with F2.

Letters are closed solids, so you can join them, subtract them from another object, or give them hair, clones or physics. Editing or sculpting the mesh turns the text into a normal object.

## Physics

The **Física** (physics) page of the panel sets what the selected object does in the simulation:

- **Tela** (cloth): hangs, folds, and collides with other objects and with itself. It needs plenty of vertices to fold well; a few thousand is a good amount.
- **Rígido** (rigid): falls and collides without deforming.
- **Aguanta** (holds): stays still until something hits it, then behaves as rigid.
- **Líquido** (liquid): see [Liquids](#liquids).
- **Fijo** (fixed): the others collide with it. It can be animated with keys, in which case it pushes them.

Press Space to see it. It is computed in the background, always starting at frame 0, and playback waits when it has to. The document doesn't change: you only see where everything would be. If you change something that affects the simulation, it is computed again.

Pin a cloth with **Por arriba** (from the top) or, coming from edit mode, with the chosen vertices and **Selección** (selection). Pinned points are shown in red and follow the object if it has keys. **Aire dentro** (air inside) inflates a closed mesh: at 1 it keeps its volume.

When you like the result, **Convertir en claves** (convert to keys) transfers the movement of a rigid object to the timeline, and **Dejar la malla como se ve** (keep the mesh as shown) turns the cloth, at that frame, into a normal mesh. Both can be undone.

Gravity and wind are on the **Mundo y cámara** (world and camera) page. Exported animations include the simulation.

### Clones

![Cubes rain on three chrome rings](imagenes/video-clones.gif)

If the object is repeated with [clones](#clones), each copy is a separate body, with the weight you set. **Rígido** and **Aguanta** copies fall and collide one by one, starting where they are at frame 0. **Fijo** copies are obstacles, and push the others as their effects or keys move them. Leave some space between copies: if they overlap at the start, they push each other away.

### Liquids

![Water falls into a glass tank and lifts three objects](imagenes/video-agua.gif)

**Líquido** fills a closed object with drops, which fall, splash and join into a smooth surface. Set the ground and the container to **Fijo**, and whatever should float or sink to **Rígido**.

- **Mana a (m/s)** (flows at): at 0, the whole object falls at once. Above 0, the object becomes a tap that keeps pouring at that speed. It pours towards the bottom of the object, and follows its keys.
- **Tamaño de gota (m)** (drop size): smaller drops give more detail and take longer. At 0 it is chosen for you. All the liquids in a scene use the same size.
- **Espesor** (thickness): from water to honey.
- **Rozamiento** (friction): how much it sticks to what it touches.
- **Peso (kg/litro)** (weight): water weighs 1. Lighter objects float.
- **Material de agua** (water material): makes it clear, with the refraction of water.

![A canvas sags under the water that falls on it](imagenes/video-lona.gif)

Cloth holds liquids too: a pinned canvas sags with the weight and keeps the water in, and a loose sheet floats and moves with it. A closed cloth with **Aire dentro** floats like a balloon.

A container needs walls thicker than a drop, or the liquid may leak through. Cloth doesn't have this limit. **Dejar la malla como se ve** turns the liquid, at that frame, into a normal mesh.

### Breaking an object into pieces

![A chrome ball flies through a brick wall](imagenes/video-muro.gif)

At the end of the same page, **Romper en pedazos** (break into pieces) cuts the selected object into 2 to 500 closed solids that fit together:

- **Trozos** (chunks): similar pieces.
- **Golpe** (hit): small pieces near the point that faces the camera, and large ones farther away.
- **Astillas** (splinters): long vertical pieces, like broken wood.
- **Ladrillos** (bricks): a wall, laid in rows.

With **Aguantan hasta que algo les da** (they hold until something hits them) checked, the object stands whole until it is struck. Without it, the pieces are loose from the first frame: a brick wall stays up on its own weight, while a ball of chunks falls apart as it lands.

To knock down a wall: break it into bricks, set the ground to **Fijo**, add a ball, also **Fijo**, give it keys so that it crosses the wall, and press Space.

## Materials

The **Material** page of the right panel controls color, metal, roughness, emission and glass, including its index of refraction. The color can carry a checker pattern, noise, or a PNG or JPEG image, tiled according to **Repeticiones** (repeats). If an image is already set, pressing **Imagen** (image) again replaces it. Images are stored inside the project.

**Colocar** (placement) sets where the pattern falls:

- **Por ejes** (by axes) projects it from the three axes, with no preparation needed.
- **Por UV** (by UV) follows the coordinates of each face. The buttons that appear below lay them out again: as a box, in non-overlapping pieces, as a cylinder or as a sphere.

Patterns and images are visible in the solid view too. The [material view](#view-styles) also shows glass, reflections and shadows; exact lighting appears only in the render (V).

**Mapas** (maps) loads images that change something other than the color:

- **Relieve** (relief) simulates bumps and cracks. It accepts a normal map or a grayscale image where lighter means higher. **Fuerza del relieve** (relief strength) adjusts it; negative values push it in.
- **Rugosidad** (roughness) and **Metal** multiply the slider's value, which is set to 1 when they are loaded. Lighter means rougher or more metallic.

Maps are placed the same way as the pattern, and are visible in the material view and in the render.

Any object with emission is a lamp. The smaller it is, the more emission it needs to give the same light.

### Material nodes

![Six materials made with nodes: wood, marble, rust, brick, stone and leather](imagenes/nodos.png)

Nodes build a material out of patterns and operations instead of images. Select an object and press N to open them at the bottom of the window.

The quickest start is a button under **Materiales hechos** (ready-made materials): wood, marble, rust, brick, stone or leather. It replaces the nodes of the object, and you can change any value afterwards.

- **Add** a node with the buttons on the left. The first one is connected to the color.
- **Connect** by dragging from the dot on the right of a node to a row of another. Any output fits any input; loops are refused.
- **Disconnect** by dragging the cable away from the input.
- **Move** a node by its header, and the view by the background or the wheel (with Shift, sideways).
- Drag a value to change it, or click it to type.

| Node | What it gives |
|---|---|
| **Dibujo** | The color, pattern or image set in the Material page |
| **Color** | A fixed color |
| **Colocar** | Moves, rotates or scales the pattern connected to it |
| **Ruido**, **Celdas**, **Ondas** | Noise, cells and waves |
| **Cuadros**, **Ladrillos** | Checker and bricks |
| **Degradado** | Turns a value into a blend of two colors |
| **Mezclar** | Mixes, multiplies, adds, subtracts or screens two colors |
| **Cuenta** | Arithmetic with two values |
| **Bordes** | Brighter where the surface turns away from you |

**Resultado** (result) is the material. A connected row replaces the slider in the Material page, except **Emisión**, which multiplies it; the others keep using the panel. **Relieve** raises the surface where the value is higher, by up to **Altura** (height).

## Compositing

![The editor with the compositing nodes open and a night look](imagenes/composicion.png)

Compositing changes the whole image once it is computed, so you can turn day into night or a render into a comic without waiting for it again. Press Shift + N, or choose **Ver > Composición de la imagen** (View > Image compositing). It opens in the same place as the material nodes, and the two buttons at the top switch between them.

The quickest start is a button under **Aspectos hechos** (ready-made looks): **Cine** (film), **Sueño** (dream), **Niebla** (fog), **Cómic**, **Noche** (night), **Antigua** (old photograph), **Estrellas** (star rays), **Píxeles** (pixels) and **Maqueta** (scale model).

![One render as it is and with five looks](imagenes/aspectos.png)

Nodes are connected, moved and removed like those of materials, except that these can also be animated. A node that changes the image goes in just before **Resultado** (result); the others are left loose for you to connect. An image input with nothing connected takes the scene.

| Node | What it does |
|---|---|
| **Escena**, **Color** | The computed image, and a plain color |
| **Distancia** (distance) | Dark near the camera and bright far away, between two distances in meters. Use it to add fog, or to blur what is far |
| **Forma** (shape) | A soft oval, box or band, to change only part of the image |
| **Tono** (tone) | Exposure, contrast, saturation, warmth and hue |
| **Luces** (lights) | Separate colors for shadows, midtones and highlights |
| **Degradado**, **Mezclar**, **Cuenta** | Two-color blend, seven ways to mix two images, and arithmetic |
| **Buscar** (find) | A mask of everything with a similar color |
| **Planos** (flat) | Reduces the image to a few tones |
| **Grano** (grain) | Film grain, different in each frame |
| **Desenfocar** (blur) | In every direction or only one. **Cuánto** accepts a mask, so each part can have its own blur |
| **Resplandor** (glow) | A halo, star rays or a horizontal streak around whatever is brighter than **Umbral** (threshold) |
| **Contornos** (outlines) | A mask of the edges of the image, or of the objects by their distance |
| **Mosaico** (mosaic) | Squares or dots |
| **Lente** (lens) | Bends the image, separates its colors and darkens the corners |
| **Mover** (move) | Moves, rotates and scales the image; outside, nothing, a repetition or a mirror |
| **Montaje** (clip) | A clip of the video editor: its image, or its outline as a mask |
| **Un objeto** (an object) | A mask of one object: the part that is seen, or all of it even if something covers it |
| **Máscara** (mask) | Turns a mask inside out, or takes the brightness, red, green or blue of an image |

### Animating the values

Press the diamond at the top of a node to save its values at the current frame. Go to another frame and change any of them, and another key is added. A filled diamond means that there is a key at this frame, and an orange outline that there are keys elsewhere; press it again to remove the key. **Clave anterior** and **Clave siguiente** (previous and next key) jump between them. Press Space to see the result move.

### Separate objects and other images

![The torus keeps its color while the rest of the scene turns gray](imagenes/separar.png)

**To change everything except one object**, as above:

1. Add **Tono** and lower **Color** to -1. The whole image turns gray.
2. Add **Mezclar**. Connect **Tono** to **Uno** and the scene to **Otro**.
3. Select the object, add **Un objeto** and press **Usar el elegido** (use the selected one). Connect it to **Cuánto**.

**To place an image, a video or a title behind an object**, add it to the timeline and set how it blends to **Solo en nodos**. Then add **Montaje**, press **Elegir...** (choose) until you see its name, and connect it to **Mezclar**. A second **Montaje** set to **Silueta** (outline) works as its mask.

Sizes are percentages of the height of the image, so the export looks like the view. Compositing comes after the scene and before the finish in **Mundo y cámara** and the clips of the video editor. It is saved in the project, applied to every exported frame, and seen in the working view, but not while you edit a mesh or sculpt.

## UV coordinates

In edit mode, the first page of the panel is **UV**. It shows the image with the selected faces on top, or all of them if none is selected.

- Dragging on the image moves the faces, and the wheel resizes them. With Shift, dragging is slower.
- Type the exact position, size and rotation below.
- **Desde la vista** (from the view) places the image on the faces just as you see them at that moment.
- **Encajar** (fit) makes them fill the image without distortion.

Extruding, beveling, cutting and the other operations preserve UVs and create them for new faces.

## Sky

On the **Mundo** (world) page, **Atmósfera** (atmosphere) computes the color of the sky and the sun from the sun's height: blue at midday and reddish at sunset. **Bruma** (haze) adds particles to the air. **Liso** (plain) is a gradient that doesn't depend on the sun. The sky is only visible in the render.

## Camera lens and finish

Two sections of the **Mundo y cámara** (world and camera) page change how the image looks. The finish is also seen in the working view, except while you edit or sculpt; the blur, only in the render.

**Enfoque de la cámara** (camera focus) blurs what is out of focus, as a real lens does. Raise **Desenfoque** (blur) until you like it. The camera focuses on whatever is in the center; **A lo elegido** (on the selection) fixes the distance to the selected object.

**Acabado de la imagen** (image finish) has six starting points: **Natural**, **Cine** (cinema), **Sueño** (dream), **Fría** (cold), **Dramática** (dramatic) and **Gris** (gray). Below them you can adjust exposure, contrast, color, warmth, glow around bright areas (**Resplandor**) and darkened corners (**Viñeta**).

Both can be animated: see [Materials, light and camera lens](#materials-light-and-camera-lens).

## Exchanging files with other programs

**Exportar modelo** (export model) saves the scene as `.glb` (glTF 2) or `.obj` with its materials and images. **Abrir** (open), or dragging the file onto the window, imports both, as well as `.gltf`.

- What carries over: geometry with modifiers applied; UVs; color, relief, roughness and metal images; and, from the material, color, metal, roughness, emission, glass and refraction.
- `.glb` keeps the position, rotation and scale of each object, but its faces are triangles. `.obj` keeps the polygons, but with positions already applied.
- `.glb` also carries the movement of objects, but not that of the camera. Bones and their poses are exported if the object has no active modifiers; if it does, it is exported static, in its current pose. Importing reads the first animation in the file and the skeletons, with their weights, poses and keys.
- Checker and noise patterns are exported as a single average color.

## Modifiers

![The same solid three times: dense, reduced and rebuilt](imagenes/mallas.png)

The **Modificadores** (modifiers) page changes the result without touching the mesh, and can be adjusted or removed at any time:

- **Espejo** (mirror) across X, Y or Z: keeps the positive half (or the negative one, if there is no other) and joins it to its reflection.
- **Redondear esquinas** (round corners): rounds the sharp edges, by width and number of steps.
- **Suavizado** (smoothing), up to 3 levels.
- **Relieve** (bumps): raises noise along the surface, by height and width, for terrain and rocks. The mesh needs enough vertices; add smoothing if it is coarse.
- **Grosor** (thickness): turns a surface into a wall, inwards or outwards.
- **Torcer, afinar y doblar** (twist, taper and bend) along the axis you choose. **Doblar** is the angle of the arc, and **Hacia** the direction it leans. The mesh needs enough divisions along the axis.
- **Repetición** (array), up to 50 copies, spaced by the distance you set.
- **Corona** (ring): copies around the vertical axis, at the radius you set.

They are applied in that order. In edit mode you work on the original mesh, and the result updates immediately. **Aplicar a la malla** (apply to mesh) turns it into editable geometry.

### Reducing and rebuilding a mesh

At the end of the same page, **Rehacer la malla** changes the mesh of the selected objects for good. Ctrl + Z brings the old one back.

- **Reducir** (reduce) leaves the percentage of triangles in **Dejar %**. It removes them first where the surface is flat, keeps borders and sharp edges, and keeps the image on the object. Use it for imported or sculpted meshes that are too heavy.
- **Malla nueva** (new mesh) builds the surface again with squares of the same size; **Cuadros** is how many fit along the longest side. Bodies that go through each other become a single surface, so it is a good start for sculpting. Holes are covered with a nearly flat surface, the image on the object is kept, and walls thinner than a square stay thin.

![An open bowl and a thin sheet, each next to its rebuilt version](imagenes/rehacer.png)

A surface that encloses nothing, such as a plane, cannot be rebuilt. Thin sheets that are slanted in all three directions may come out somewhat thicker, and thin rods or needles can still break up.

Both are also in the **Objeto** (object) menu, with fixed values: half the triangles, and 64 squares.

In the same menu, **Ceñir al último elegido** wraps the other selected objects around the surface of the last one, like a cover. They need enough vertices to follow it.

## Hair

![Hair, curls and hedgehog spines in the live render](imagenes/pelo.png)

Select an object and choose **Objeto > Poner pelo** (Object > Add hair), or open the hair page in the right panel. The first settings adapt to the size of the object.

| Section | Settings |
|---|---|
| Pelo (hair) | Number of hairs, segments, length and thickness. More segments bend more smoothly. |
| Peinado (style) | Messiness, weight, clumps, curl and number of turns. Tight curls need 12 or more segments. |
| Color del pelo (hair color) | Root and tip colors, variation between hairs and roughness. |
| Dónde crece (where it grows) | The whole object, or only some faces: press Tab, select the faces and press **Selección**. |

Hair falls with gravity, so it changes when you turn the object. It follows poses, animation and cloth. It is hidden while you edit the mesh.

**Vaivén** (sway) makes hair lag behind when its object moves with keys, swing when it stops, and bend with the wind of the world page. At zero it stays still. You can jump to any frame: there is nothing to compute first.

The working view draws fewer, thicker hairs when they would be thinner than a pixel. The render always uses all of them.

### Combing

![Combing mode: a parting down the middle, with symmetry](imagenes/peinado.png)

Press P, or **Peinar** (comb) on the hair page, and drag over the object. If it has no hair yet, it gets some.

| Key | Tool | What it does |
|---|---|---|
| 1 | Peinar (comb) | Lays the hair in the direction you drag. |
| 2 | Cortar (cut) | Shortens it, down to the skin if you insist. |
| 3 | Alargar (lengthen) | Makes it longer, up to four times. |
| 4 | Levantar (lift) | Stands it back up. |
| 5 | Alisar (smooth) | Evens out direction and length. |

Hold Shift to smooth with any tool, or Ctrl to do the opposite: cut instead of lengthen, lift instead of comb. Shift + wheel changes the size of the brush. **Simetría en X** (X symmetry) repeats each stroke on the other side. **Quitar lo peinado** (remove combing) goes back to how the hair grows by itself. P, Tab or Esc leaves the mode.

What you comb survives changing the number of hairs, their settings, or the mesh.

## Particles

![A campfire, sparks, confetti and dice, all particles, in the live render](imagenes/particulas.png)

Select an object and choose **Objeto > Echar partículas** (Object > Emit particles), or open the particles page in the right panel. Six recipes give you a starting point: **Fuego** (fire), **Humo** (smoke), **Chispas** (sparks), **Lluvia** (rain), **Nieve** (snow) and **Confeti** (confetti). For rain and snow, use a plane high above the scene and turn it over (R X 180) so that it faces down. Press Space to see them move.

| Section | Settings |
|---|---|
| Nacimiento (birth) | How many are born in total, how long they live, the first and last frame, their speed, how much they spread and how much they differ. Start before frame 0 to have them already in the air at the beginning. |
| Movimiento (motion) | Weight (negative rises), how much the air and the wind carry them, swirl, bounce and whether the floor stops them. The wind is on the Mundo (world) page. |
| Cómo se ven (looks) | Balls, flakes, sparks stretched along their path, or copies of another object; size, how much they shrink, glow, roughness, and colors at birth and at death. **Esconder el objeto** (hide the object) shows only the particles. |

To use another object as the particle, click it first, then Shift + click the emitter, and press **Objeto**. Each copy keeps the material of that object, which you can then hide with its eye.

Particles that glow light up the scene in the render. A moving emitter leaves a trail behind it.

![Snow resting on a cube and a ring, next to a ball of fur in the wind](imagenes/choques.png)

To make particles hit an object, select it and choose **Fijo** (fixed) on the physics page. It can be animated: it pushes the particles it meets.

## Play mode

![A small robot next to a pile of crates, with the score at the top](imagenes/juego.png)

Press **F5**, or the play button at the right end of the top bar, to walk around your scene. With an object selected, that object is the character and you see it from behind. With nothing selected, you see through its eyes.

| Key | Action |
|---|---|
| W, A, S, D or the arrows | Walk |
| Mouse | Look around |
| Space | Jump; in the water, swim up |
| Shift | Run |
| Wheel | Move the camera closer or farther |
| R | Start again |
| Esc or F5 | Back to the editor |

The character climbs steps and slopes, bumps into everything visible and pushes the rigid objects of the [physics](#physics). Keyed animation runs too. Nothing that happens while you play changes your scene: when you leave, everything is where you left it.

**Walking.** The character moves its legs and arms by itself, at the pace it walks. Three kinds of character work without preparing anything:

- **Made of pieces**, with the legs and arms as [children](#controls) of the body. Edilpir finds them by their shape and place. Names such as "Pierna izquierda" or "Left arm" help.
- **With bones.** It finds the chains of bones that make the legs and arms.
- **With your own animation.** If the object has bones and keys, those keys are the walk: they repeat at the speed of the steps and pause when it stops.

**Cloth and water.** The character stands on cloth, which sags under its feet, and pushes aside a sheet that hangs in its way. In a [liquid](#liquids) it floats, moves more slowly and splashes when it falls in. Hold Space to swim up and climb out.

**Make a game without programming.** The **Juego** (game) page of the right-hand panel says what each object does during play:

| Option | What it does |
|---|---|
| **Gira** (spins) | Turns around an axis, in degrees per second |
| **Va y viene** (back and forth) | Moves along an axis and returns. Whoever stands on it rides along |
| **Se recoge** (pick up) | Floats and spins; disappears when touched and gives points |
| **Trampolín** (springboard) | Throws whoever steps on it to the height you choose |
| **Peligro** (danger) | Sends whoever touches it back to the start |
| **Meta** (goal) | Reaching it wins. Without a goal, picking up everything wins |
| **Se atraviesa** (walk through) | Visible, but nothing bumps into it |
| **Agua** (water) | You swim inside it. A plane works as a sea: everything below it is water |

Children go along with their parent, so a coin can be made of several pieces. To see it all working, open the **Juego** scene on the start screen: pick up the eight coins and reach the ring.

**Share your game.** Select the character, or nothing for a first-person game, and choose **Archivo ▸ Exportar juego...** You get a single program that opens straight into the game, with nothing to install; Esc closes it. It takes the size of Edilpir plus your scene. Because it contains Edilpir, it is distributed under the same license, the GPL: whoever receives it must be able to get the source code of the program.

The picture is drawn at a lower resolution when the computer can't keep up, and sharpens again when it can. If you switch to another window, the game pauses.

## Behavior nodes

![The node panel under the scene, with an enemy that chases the player](imagenes/comportamientos.png)

Behavior nodes say what an object does during play by connecting boxes: on the left, *when*; on the right, *what*. They need no programming and nothing to install.

1. Select an object and, on the **Juego** page, press **Abrir los nodos** (open the nodes). They are also in the node panel (N), on the **Al jugar** (during play) tab.
2. Start with one under **Comportamientos hechos** (ready-made behaviors): **Moneda** (coin), **Puerta** (a door that opens when you come near), **Enemigo** (enemy), **Ascensor** (lift), **Lámpara** (a lamp you switch with E) or **Disparar** (shoot with a click). It replaces the nodes of the object.
3. Change the values, or add your own nodes with the buttons on the left.
4. Press F5 to play.

Nodes are connected, moved and removed like those of [materials](#material-nodes).

| Nodes | What they do |
|---|---|
| **Empezar**, **Tecla**, **Tocarlo**, **Cerca** | When play starts; while a key is down; when the player touches the object; when the player is near, and also in sight if you choose so |
| **Cada rato**, **Esperar**, **Interrup.** | Every few seconds; some time after; on and off in turns |
| **Juntar**, **Comparar** | Both, either, or one without the other; greater than, less than or equal |
| **Dato**, **Azar**, **Contar**, **Cuenta**, **Despacio** | A value of the game, such as the seconds played; a random number; how many times something has happened; arithmetic; a value that changes little by little |
| **Mover**, **Girar**, **Colocar**, **Perseguir**, **Tamaño** | Move, turn, place with respect to where it started, chase the player, resize |
| **Color**, **Ocultar**, **Empujar**, **Copiar** | Color and glow, hide, throw an object or the player, create a copy |
| **Puntos**, **Mensaje**, **Sonido**, **Partida** | Give points, show a text, play a sound, and win or go back to the start |

An action with nothing connected to **Cuándo** (when) runs all the time. One that happens at once, such as giving points or creating a copy, runs each time its signal turns on, and not again until it has turned off. An object can have nodes and a script at the same time, and exported games include both.

## Scripts

![The code panel under the scene, with a script that makes a coin spin and pulse](imagenes/codigo.png)

When the options of the **Juego** page aren't enough, write what an object does. Each script can be in C, Zig, Fortran or assembly, and one project can mix them.

To run scripts while you create, you need a compiler. Whoever plays an exported game doesn't.

- **For C, Zig and assembly:** [Zig 0.14](https://ziglang.org/download) compiles all three. Put it in your `PATH`, or its full path in the `EDILPIR_ZIG` variable.
- **For Fortran:** that one, and a 64-bit gfortran as well. On Windows, [MSYS2](https://www.msys2.org) (package `mingw-w64-ucrt-x86_64-gcc-fortran`) and [w64devkit](https://github.com/skeeto/w64devkit) include it; on Linux, it is the `gfortran` package. Edilpir looks in the usual folders and in the `PATH`, or you can give its full path in `EDILPIR_FORTRAN`.

1. Select an object. On the **Juego** page, under **Script**, choose the language and a starting point: **En blanco** (blank), **Girar y latir** (spin and pulse), **Perseguir al jugador** (chase the player), **Puerta que se abre** (door that opens) or **Disparar** (shoot). Assembly has one, which spins.
2. The code opens below the scene. F4 opens and closes it.
3. Write. When you pause, Edilpir checks the script. If something is wrong, the message appears below; click it to go to the line.
4. Press F5 to play.

Undo works as in the rest of the program, and the script is saved inside the project.

This one, in C, moves an object with the arrow keys and makes the player jump:

```c
#include "edilpir.h"

void al_actualizar(Objeto yo, float segundos) {
    if (tecla(DERECHA)) mover(yo, 3 * segundos, 0, 0);
    if (tecla_pulsada('E') && en_suelo()) saltar(2);
}
```

The same one in Fortran:

```fortran
subroutine al_actualizar(yo, segundos)
  use edilpir
  integer, intent(in) :: yo
  real, intent(in) :: segundos

  if (tecla(DERECHA)) call mover(yo, 3 * segundos, 0.0, 0.0)
  if (tecla_pulsada('E') .and. en_suelo()) call saltar(2.0)
end subroutine
```

A script writes the functions it needs out of these three:

| Function | When it runs |
|---|---|
| `al_empezar(yo)` | Once, when play starts or when the copy is created |
| `al_actualizar(yo, segundos)` | On every image. `segundos` is the time since the last one |
| `al_tocar(yo, jugador)` | When the player starts touching the object |

`yo` is the object that carries the script. Distances are in meters, angles in degrees, and Y points up. These are the functions they can call; the names are the same in every language, and the code panel explains the one at the cursor:

| For | Functions |
|---|---|
| Place, turn and size | `posicion`, `giro`, `tamano`, `poner`, `poner_giro`, `poner_tamano`, `mover`, `girar`, `avanzar`, `mirar_a` |
| Objects | `jugador`, `buscar`, `nombre`, `existe`, `visible`, `mostrar`, `colorear`, `brillar`, `copiar`, `borrar`, `memoria` |
| Measuring | `distancia`, `se_tocan`, `hay_paso`, `tiempo`, `azar` |
| Keyboard and mouse | `tecla`, `tecla_pulsada`, `raton_x`, `raton_y` |
| The game | `saltar`, `en_suelo`, `empujar`, `puntos`, `puntos_total`, `ganar`, `perder`, `sonar`, `mensaje`, `escribir` |

**With physics.** `mover`, `girar` and `avanzar` give a rigid object the speed of that movement, so it pushes what it meets and keeps going when you stop. `poner` takes it to another place without speed, and `empujar` throws it. An object created with `copiar` falls and collides if the original did, and its children run their own scripts and nodes.

Several objects can share a script. Global variables are shared between them; to give each object its own, use `memoria(yo)`, which returns 16 numbers.

**If a script fails**, only the script stops. Scripts run in a separate program, so an error, or a loop that never ends, closes that program and Edilpir tells you which script it was.

**Scripts written by others.** A script can do anything a program can do on your computer. The first time you play a project with scripts that you didn't write here, Edilpir asks before running them. Say yes only if you trust where the project came from.

Exported games carry their scripts already compiled.

## Command line

```
edilpir-cli render output.png [file] [samples]
edilpir-cli animate output.mp4 scene.edil [samples]
edilpir-cli convert input.edil output.glb
edilpir-cli bench [file]
edilpir-cli bench-render [file]
edilpir-stress [objetos | malla | pesos | caos | archivos | solidos | cambiar | cielo] [seconds] [seed]
```

These two programs are built together with the editor; [BUILDING.txt](BUILDING.txt) says how and where they end up.

`animate` writes a video if the name ends in `.mp4`, `.avi` or `.gif`, and a folder of images if it doesn't.

The stress tests cover objects, meshes, weights, random input, damaged files, chained solid operations, import and export, and sky accuracy, in that order. Each benchmark takes about 30 seconds. Close other programs to get reliable figures.

## Current limitations

- Linux support is an early preview: it is tested automatically on a virtual display, but not yet on a real desktop. Sound there uses the `aplay` program and has not been tested; without it, playback is silent.
- Play mode has one character with the shape of a capsule. The objects of the **Juego** page act on the character, not on each other. An exported game runs only on the system it was exported from, and on Linux it has only been tested with a simulated display.
- Walking animation expects a body that stands along Y, with two or four legs. Other shapes only sway a little.
- Scripts: above 30 meters per second, `mover` counts as a jump to another place and gives no speed. Copies of a cloth or a liquid don't take part in physics. The assembly ones are for Intel and AMD processors. On Linux, the clipboard of the code panel only works inside Edilpir.
- Behavior nodes: up to 48 per object, and only the original creates copies, so they can't multiply without end.
- Letters outside Western European languages appear as `?` in the interface.
- Edit mode supports meshes of up to 1,000,000 faces. With a million selected, moving them runs at about 25 frames per second.
- Sculpting is fluid with hundreds of thousands of triangles. With a million, it runs at about 60 frames per second, or 40 with dynamic detail.
- Objects, the camera, bones, materials, light and the camera lens can be animated. Wind, gravity, images and the values of material nodes cannot.
- The blur is only seen in the render, and an orthographic view has no blur.
- A curve has a single line of up to 2,000 points. What travels along it follows the shape it had when you pressed the button.
- A child follows the position, rotation and scale of its parent but doesn't slant: with a parent stretched along a single axis, a turned child keeps its right angles. `.glb` and `.obj` files get every object in its final place, without the hierarchy.
- In a simulation, a rigid object falls on its own even if it depends on another one. A child set as an obstacle moves with its parent.
- Breaking needs a closed object and makes up to 500 pieces. They are separate objects without a common parent, and the cut uses the same material as the outside.
- With automatic weights, small dents may appear at armpits and groins; painting weights fixes them. Very large rotations make the joint narrower.
- A skeleton can have up to 255 bones and belongs to a single object. If several objects share one in a glTF file, each gets its own copy.
- Bones only rotate. If a glTF file also moves or resizes them, the rotation is imported and a warning is shown.
- Up to 16 sounds per project, of up to ten minutes in stereo each, from uncompressed `.wav`, `.mp3`, `.flac`, `.m4a`, `.ogg` or `.opus` files. High-efficiency AAC loses its highest frequencies. Sound with more than two channels is mixed down to stereo. They take the space of uncompressed sound in the project: about 10 MB per minute.
- Up to 24 clips in the video editing rows. Videos can be `.mp4`, `.mov`, `.m4v`, `.webm` or `.mkv` with H.264, H.265 (also called HEVC), VP9 or AV1, all of them in 8 or 10-bit color, or `.avi` with Motion JPEG images, such as those Edilpir exports. HDR videos are converted to the colors of a normal screen. Interlaced H.264, from older cameras and TV, also works, and the comb-like edges it leaves on moving things are smoothed out. VP8, interlaced H.265, 12-bit color, color other than 4:2:0 and AV1 files with several image sizes inside need converting first; the program tells you so. The sound of a video can be AAC, MP3, Opus, Vorbis or uncompressed; with any other, such as AC-3, the video comes in without sound. An H.264 frame at 1080p takes about 25 ms in order and about 40 when jumping to it. Decoding a 10-bit 4K H.265 frame takes about 30 ms and a 4K VP9 one about 15; an AV1 one at 1080p, about 14. While a video plays, the next frame is prepared ahead, so 24 frames per second are within reach on a 6-core processor; heavier files, or a busy scene, may drop frames. Exporting isn't affected. Playing backwards is slower. Each file can take up to 512 MB. The fades, the slow zoom and the blend mode of a clip have no keys.
- An exported `.mp4` uses H.264 with 8-bit color and a fixed quality, up to 4096 × 2304 pixels.
- An `.avi` can take up to 4 GB. Its frames are compressed one by one, so it takes more space than modern formats.
- Clones: up to 20,000 per object. Physics accepts up to 4,000 copies per scene, or 4 million triangles; it ignores their appearance effect, so all of them are there from the start. The copies of a cloth or a liquid all move the same way. Rounded cubes repeated 576 times take about 41 ms per frame, and 1,056 about 91; a tight pile of about 4,000 cubes takes about 75 ms on average and 110 at the worst moment. Balls are quicker, and rings and other hollow shapes slower: 1,000 rings take about 50 ms on average. While you edit or sculpt the original, only it is shown.
- 3D text uses one font, the first suitable one found in the system, and a single line. A project keeps its letters on a computer without that font, but changing the text there uses another one.
- Physics uses every thread. On an i5-10400, a cloth with 10,000 vertices takes 12 to 14 ms per frame, and 200 colliding boxes take 12 to 19 ms.
- Liquids: up to 100,000 drops; 12,000 with three floating objects take about 39 ms per frame. Wind carries the splashes and pushes the surface a little. They don't wake objects set to **Aguanta**, and wet cloth doesn't change color. A canvas under 170 kg of water stretches by about 1 %. Drops that fall 10 m below everything else disappear.
- Cloth collides at its vertices: a spike finer than the mesh can poke through between them. Very fast collisions between cloths can pass through.
- Orthographic is a property of the view: it isn't saved in the file or animated with the camera.
- Joining and subtracting need closed objects. The commands that apply the result at once also need them without bones or animation. All of the result gets a single material.
- Unapplied solids are recalculated on every change: about 11 ms for an object of 40,000 triangles and 55 ms for one of 250,000. Physics ignores them: an object collides as if it had no cuts.
- The scale of an animated object can't be applied to its mesh.
- The simulation itself isn't saved in the file, only its settings; it is computed again when you open it. Models are exported as they are at the start, except for anything converted to keys or to a mesh.
- Computed frames can take up to 1 GB. If they don't fit, the simulation stops and says so.
- A rigid object or an unpinned cloth ignores its keys: it starts from where it is at frame 0.
- With several objects selected, the panel changes the same value in all of them, but buttons that add or remove something (hair, particles, clones, pins, UVs) only act on the last one.
- Box selection doesn't select what is covered.
- With active modifiers, faces selected in edit mode are only marked by their edges.
- The result of the modifiers can't exceed 4 million triangles.
- Cameras, lights, morph targets and compressed meshes are not read from glTF. Emission and ambient occlusion images are ignored. Files that require an unknown extension are rejected with a message.
- A material can have up to 48 nodes, and their values can't be animated. The solid view shows only their color; roughness, metal and relief appear in the material view and in the render. Other formats don't have these nodes: `.glb` and `.obj` get the average color and values.
- In the render, the outline of an object follows depth of field and what is seen through clear glass; in the working view it has hard edges. What a **Montaje** or **Un objeto** node shows can't be animated, and the keys of nodes always change smoothly and have no curves. Up to 48 nodes. At 1080p, each object outline adds about 30 ms, or 50 when exporting. At 1080p, the ready-made looks add from 20 to 120 ms to each image. In the working view the light is estimated from the colors on screen, so the glow is weaker than in the render.
- Hair sways with the keys of its object and with the wind, but not with its bones or with a physics simulation until you convert it to keys. It doesn't collide. An object can have up to 200,000 hairs, or 4 million triangles of hair. A scene with 42,000 hairs renders about three times slower than one without.
- With unapplied solids, hair limited to some faces may lose part of its area where the cut goes through.
- Exported models get the hair as a separate mesh with a single color, in its current pose. Particles are not exported to other formats; they do appear in images and video.
- Particles collide with the floor and with objects set to **Fijo** (fixed) on the physics page, not with each other. Details finer than about 1/50 of the size of the object are approximated, one with bones counts as in its rest pose, and one with unapplied solids, as it is seen now. An object can emit up to 100,000. They follow the keys of the object that emits them, but not a physics simulation until you convert it to keys, and from an object with bones they leave from its rest pose.
- When an image is placed by axes on a curved surface, the seam between projections becomes jagged if it is converted to UV or exported.
- Images must be non-interlaced PNG, or 8-bit grayscale or RGB JPEG (not CMYK), of up to 16 million pixels. Transparency and the orientation recorded by some cameras are ignored.
- Glass doesn't focus light (no caustics): its shadow is straight and tinted.
- The knife must cut across faces from side to side; it can't end in the middle of one.
- Bones deform an object incorrectly if it is scaled differently on each axis. Entering skeleton mode for the first time applies the scale by itself; if you stretch the object afterwards, press Ctrl + A.
