# Edilpir: documento maestro

**Create without limits.**

Revisión 23, diciembre de 2026. La sección 12 resume qué cambió respecto a la primera versión y por qué.

## 1. Qué es

Edilpir es una plataforma nativa de creación digital 3D, con arquitectura propia, diseñada para rendir bien en cualquier equipo.

**Identidad inicial:** el programa 3D que abre al instante y va fluido en un PC sin tarjeta gráfica.

**Visión a largo plazo:** reunir modelado, escultura, animación, render, simulación, geometría procedural, materiales, texturizado, composición, vídeo y CAD en un mismo entorno, y competir con Blender, Maya, Houdini y Fusion en aspectos concretos y medibles.

La visión marca la dirección. Lo que se construye en cada momento lo marca la hoja de ruta (sección 9).

![El editor](imagenes/editor.png)

![Render por CPU, en vivo dentro del editor](imagenes/render.png)

## 2. Principios

1. **Rendimiento medido.** Ninguna afirmación ni optimización se acepta sin un benchmark reproducible.
2. **CPU-first.** Todo funciona sin GPU. En el futuro la GPU podrá ser un acelerador opcional, nunca un requisito.
3. **Equipos modestos primero.** Poca RAM, inicio rápido, carga bajo demanda y cero consumo de CPU en reposo.
4. **Independencia tecnológica.** Los componentes esenciales son propios. Una dependencia externa se justifica por escrito.
5. **Multilenguaje con criterio.** Cada parte usa el lenguaje que mejor encaja, y las reescrituras se justifican midiendo.
6. **Modularidad.** Cada subsistema se compila, prueba y sustituye por separado.
7. **Siempre hay algo que funciona.** Cada versión es un programa utilizable de principio a fin, aunque sea pequeño.

## 3. Lenguajes

Edilpir es multilenguaje, con una lista cerrada: Zig, Rust, C, Fortran, ensamblador y Free Pascal. Cada uno se usa donde encaja mejor.

| Lenguaje | Papel | Estado |
|---|---|---|
| Zig | **Núcleo.** Hoy: matemáticas, mallas, rasterizador, path tracing, animación, esqueletos, escultura, imágenes (PNG y JPEG), formato `.edil`, escena, historial, física, reparto entre hilos, render completo, sólidos, luz del cielo, OBJ, controles de la interfaz, todos los paneles y buena parte del editor (cámara, herramientas, selección, pinceles, huesos y contornos) | En uso y creciendo |
| Rust | El documento abierto y el reparto de órdenes del editor, ventana, glTF y entrada segura al núcleo | En uso; se irá sustituyendo |
| C | Reducción de ruido y conversión de color | En uso |
| Fortran | Patrones de medida en doble precisión: el cielo (`tools/cielo.f90`), la luz que devuelven los metales rugosos (`tools/metal.f90`) y la que conserva el vidrio esmerilado (`tools/vidrio.f90`), estos dos con las mismas fórmulas (`tools/microfacetas.f90`) | En uso desde la revisión 20. Es opcional: para compilar Edilpir no hace falta |
| Assembly | Suma de comprobación (CRC-32) de los PNG y, con AVX2, la parte más repetida de la reducción de ruido | En uso desde la revisión 12, en x86-64. Se añade donde gane en un benchmark |
| Free Pascal | Revisor de proyectos `.edil` (`tools/revisor.pas`): lee el formato por su cuenta y vigila al lector y al escritor principales | En uso desde la revisión 19. Es opcional: para compilar Edilpir no hace falta |

**Excluidos:** C++, Python y TypeScript.

Zig compila también el código C para cualquier destino, así que basta con instalar Rust y Zig 0.14.

Zig, Rust y C pasan por LLVM y rinden igual si el algoritmo es el mismo. Medido aquí, con un hilo y AVX2:

| Rutina | Rust | Zig | C |
|---|---|---|---|
| Proyectar 16 384 vértices | 21,0 µs | 20,4 µs | 19,9 µs |
| CRC-32 de 256 KB | 529 µs | 529 µs | 526 µs |

Por eso, entre esos tres, el lenguaje se elige por comodidad, seguridad y herramientas, no por velocidad.

El ensamblador sí gana cuando el procesador tiene una instrucción que los otros no aprovechan. Con la multiplicación sin acarreo (PCLMULQDQ), el CRC-32 pasa de 2,05 a 14,7 GB/s. Si el procesador no la tiene, se usa la versión en Zig, y una prueba comprueba que las dos dan lo mismo.

**El núcleo pasa a ser Zig.** Desde la revisión 8, los cálculos nuevos nacen en Zig (`crates/kernels/native`). Lo que ya existe en Rust se traslada por módulos, en este orden:

1. Matemáticas y geometría. **Hecho** en la revisión 9.
2. Rasterizador. **Hecho** en la revisión 10.
3. Escena, historial y formato. **Hecho** entre las revisiones 11 y 12.
4. Interfaz, editor, tareas y ventana. **Empezado** en la revisión 12: el dibujo y los controles de la interfaz (texto, botones, deslizadores y campos) ya están en Zig. En la revisión 13 pasan la cámara, la proyección, las herramientas de mover, girar y escalar, y toda la selección del modo edición. En la revisión 14, el reparto entre hilos y el panel de animación entero: controles, regla, claves, curvas y reproducción. En la revisión 15, los demás paneles (barra superior, herramientas, panel derecho con sus páginas y barra de estado) y la construcción del BVH. En la revisión 16 nacen ya en Zig los menús, el buscador de acciones, los iconos y lo que se agarra en la vista. Los modos del editor siguen en Rust, igual que la ventana.

Cada módulo se cambia cuando el nuevo pasa las mismas pruebas y no es más lento. Hasta entonces sigue el anterior, para que siempre haya un programa que funciona. No se espera más velocidad por el cambio. Lo que se pierde es la comprobación de memoria y concurrencia que hace el compilador de Rust. Se compensa de tres maneras: cada módulo comprueba sus datos de entrada, las compilaciones de prueba vigilan cada índice y hay pruebas de estrés.

La geometría se comparó con la anterior con decenas de miles de operaciones al azar: mismas caras y vértices, y ninguna coordenada difiere más de 0,0000002. Además salió más rápida, pero por guardar las caras en listas seguidas en vez de una lista por cara, no por el lenguaje.

El rasterizador se comparó dibujando 500 escenas al azar con el anterior: de 42,6 millones de píxeles difieren 100, y 99 de ellos en una sola unidad de color. Es entre un 7 % y un 50 % más rápido, según la escena y los hilos, porque ahora recorre ocho píxeles a la vez de forma explícita.

El formato y las imágenes se compararon convirtiendo cuatro proyectos y 46 millones de píxeles de fotos JPEG: los archivos y los píxeles son idénticos. Leer PNG es 1,8 veces más rápido, por el algoritmo; escribirlos tarda lo mismo y leer JPEG, un 4 % más. Como leen archivos ajenos, estos módulos se compilan siempre con las comprobaciones de índices activadas.

La escena y el historial se compararon convirtiendo cinco proyectos a `.edil` y a `.glb`: los archivos son idénticos. Con 50 000 objetos, dibujar la vista cuesta 1 ms más que antes y moverlos, unos 13 ms menos. Las mallas y las imágenes siguen siendo de Rust, que las presta al núcleo contando referencias. La interfaz se comparó píxel a píxel en 100 imágenes durante 700 acciones al azar, sin diferencias achacables al cambio.

En la revisión 18 las copias de la escena comparten la lista de objetos hasta que alguna la cambia: con 50 000 objetos, 200 pasos de historial pasan de ocupar 76 MB a no notarse. También se reparten entre hilos la preparación y los vértices del dibujo, y mover un objeto entre esos 50 000 baja de unos 40 ms a 18. El estrés con acciones al azar encontró en ese cambio una escritura fuera de sitio al añadir a una lista compartida vacía; está corregida y tiene su propia prueba.

En la revisión 19 las versiones de una malla comparten lo que no cambia. Mover vértices, posar o esculpir sin crear detalle ya no copia los polígonos, y los pesos van en páginas de 128, de las que una pincelada solo copia las que toca. El historial cuenta solo lo que añade cada paso: pintando sobre un millón de triángulos, el tope de 512 MB obligaba a olvidar los pasos más antiguos y ahora caben los 200 en unos 170 MB.

En la revisión 20 pasan a Zig los sólidos, que estaban en C++, y la luz del cielo, la lectura y escritura de OBJ y la unión de vértices repetidos de glTF, que estaban en Rust. Las cuatro cosas van más rápidas porque cambia el método, no por el lenguaje:

- **Sólidos.** Buscar qué triángulos se tocan, cortarlos, decidir qué queda y soldar se reparte entre los hilos. Lo que cae fuera de la zona común no se examina.
- **Cielo.** Una tabla guarda cuánta luz deja pasar el aire en cada dirección, otra guarda los rebotes, y el paso por la sombra de la Tierra se calcula exacto en vez de a saltos.
- **OBJ.** El archivo se lee por trozos entre los hilos, con los decimales redondeados exactamente.
- **Selección y edición.** También se reparten. Mover una malla ya no obliga a comprobar otra vez los polígonos, que son los mismos.

El lector de JSON se queda en Rust: trabaja con árboles pequeños y no ganaría nada.

En la revisión 21 pasa a Zig toda la organización del render (`render.zig`): colocar los objetos, elegir qué lámparas muestrear, repartir las baldosas, acumular las pasadas y encadenar los filtros. En Rust solo queda guardar los árboles de las mallas y prepararlos en segundo plano. Las imágenes sin filtrar salieron idénticas, bit a bit, a las de antes del traslado. Lo que cambia es el método:

- **Colocar los objetos y repartir la luz entre los triángulos de las lámparas** se hace entre todos los hilos.
- **Elegir una lámpara** entre un millón de triángulos ya no exige buscar por mitades en toda la lista: una guía dice por dónde empezar.
- **Al mover la cámara** ya no se borra la imagen anterior: la primera muestra escribe encima.
- **Reducción de ruido.** Cada fila se convierte una vez y no veinticinco, los datos van en 16 bits con AVX2 y la suma de los 25 vecinos está en ensamblador (`taps.S`), que la mantiene entera en registros. La imagen cambia como mucho en 2 niveles de 255. En los demás procesadores hace lo mismo una versión en C.

La selección del modo edición se comparó con la anterior en 7500 acciones al azar sobre cinco mallas: los mismos elementos elegidos y las mismas marcas. La física nació ya en Zig. Los paneles se compararon en 8800 acciones al azar: la misma imagen y el mismo documento, bit a bit, tras cada una.

**Fronteras.** Entre lenguajes se usa la ABI de C, con datos contiguos. La entrada no se copia; las mallas nuevas se copian una vez al volver. Las llamadas se hacen por baldosas o grupos de filas, nunca por elemento. Los núcleos se compilan para x86-64 básico y para AVX2, y se elige al arrancar.

En la revisión 22 pasan a Zig las pinceladas de escultura y de pesos (`stroke.zig`), que ahora comparten el mismo recorrido, y el dibujo y la selección de huesos (`rig.zig`). El pincel de arrastrar ya solo toca los vértices de su zona. Con un millón de triángulos, alternando los dos programas, cada pincel tarda entre un 5 y un 35 % menos por fotograma, según la pasada.

En la revisión 23 se quita lo que estaba escrito dos veces, sin que cambie ni un píxel: la vista y el render comparten la descripción de las superficies (`look.zig`) y su color (`shader.zig`), los dos programas de medida comparten sus fórmulas, y las barras y los menús, sus acciones. Los nodos de los materiales ya nacen en Zig.

## 4. Dependencias externas

Una dependencia se evalúa por rendimiento, memoria, seguridad, licencia, mantenimiento, compatibilidad, necesidad y coste de integración. No se reinventan estándares, protocolos ni servicios del sistema operativo.

Estado actual: **ninguna** aparte de la biblioteca estándar de Rust y las bibliotecas del sistema. Para compilar hace falta Zig.

## 5. Arquitectura

### Existente

| Módulo | Lenguaje | Responsabilidad |
|---|---|---|
| `crates/math` | Rust | Tipos y sumas de vectores; el resto está en `math.zig` |
| `crates/kernels/native/scene.zig`, `track.zig`, `memory.zig` | Zig | Núcleo: objetos, escena, historial, curvas de animación y memoria |
| `crates/kernels/native/tasks.zig` | Zig | Núcleo: hilos persistentes y reparto dinámico |
| `crates/kernels/native/ui.zig` | Zig | Núcleo: lienzo, texto y controles de la interfaz |
| `crates/kernels/native/timeline.zig` | Zig | Núcleo: panel de animación, con la regla, las curvas y la reproducción |
| `crates/kernels/native/menus.zig` | Zig | Núcleo: lista única de acciones, de la que salen los menús, el buscador y las explicaciones de los botones |
| `crates/kernels/native/icons.zig` | Zig | Núcleo: iconos, descritos con trazos y dibujados a cualquier tamaño |
| `crates/kernels/native/gizmo.zig` | Zig | Núcleo: flechas, aros y cubos para transformar, y bola de ejes |
| `crates/kernels/native/bars.zig`, `side.zig` | Zig | Núcleo: barra superior, herramientas, barra de estado y panel derecho con sus páginas |
| `crates/kernels/native/render.zig`, `stage.zig` | Zig | Núcleo: organización del render, con la colocación de los objetos, las lámparas, las pasadas y los filtros |
| `crates/kernels/native/bvh.zig`, `nodes.zig` | Zig | Núcleo: construcción del árbol de cajas del render, entre todos los hilos |
| `crates/kernels/native/physics.zig`, `collide.zig` | Zig | Núcleo: telas, cuerpos rígidos, obstáculos, viento y distancia a una malla |
| `crates/kernels/native/view.zig`, `select.zig` | Zig | Núcleo: cámara, herramientas del ratón y selección del modo edición |
| `crates/kernels/native/crc.S`, `taps.S` | Assembly | Núcleo: CRC-32 y suma de vecinos de la reducción de ruido |
| `crates/kernels/native/image.c` | C | Núcleo: reducción de ruido y conversión de color |
| `crates/kernels/native/shape.zig` | Zig | Núcleo: torcer, afinar, doblar y relieve de ruido |
| `crates/kernels/native/skeleton.zig` | Zig | Núcleo: posturas, reparto de la malla entre huesos, pincel de pesos, deformación y cadenas que siguen a un punto |
| `crates/kernels/native/project.zig` | Zig | Núcleo: lectura y escritura de `.edil` |
| `crates/kernels/native/picture.zig`, `jpeg.zig`, `compress.zig` | Zig | Núcleo: PNG, JPEG, compresión, niveles de detalle y relieve |
| `crates/kernels/native/sculpt.zig` | Zig | Núcleo: pinceles y detalle dinámico (partir, unir y girar aristas) |
| `crates/kernels/native/stroke.zig`, `rig.zig` | Zig | Núcleo: pinceladas de escultura y de pesos, y dibujo y selección de huesos |
| `crates/kernels/native/outline.zig` | Zig | Núcleo: contorno con líneas de las piezas que cortan a otras |
| `crates/kernels/native/raster.zig` | Zig | Núcleo: rasterizador por baldosas, dibujos e imágenes, contorno, cuadrícula, líneas y puntos |
| `crates/kernels/native/math.zig` | Zig | Núcleo: vectores, giros e inversas |
| `crates/kernels/native/geometry.zig` | Zig | Núcleo: edición de polígonos, coordenadas UV, modificadores, primitivas y subdivisión (Catmull-Clark y Loop) |
| `crates/kernels/native/solid.zig` | Zig | Núcleo: suma, resta e intersección de sólidos |
| `crates/kernels/native/sky.zig` | Zig | Núcleo: luz del cielo y del sol a través de la atmósfera |
| `crates/kernels/native/obj.zig`, `unique.zig` | Zig | Núcleo: lectura y escritura de OBJ, y vértices repetidos |
| `crates/kernels/native/shader.zig`, `look.zig` | Zig | Núcleo: color y material de cada punto, con sus imágenes, dibujos y nodos; lo usan la vista y el render |
| `crates/kernels/native/graph.zig` | Zig | Núcleo: panel de nodos y materiales hechos |
| `crates/kernels/native/trace.zig`, `glass.zig` | Zig | Núcleo: trazado de caminos; la tabla del vidrio la escribe `tools/vidrio.f90` |
| `tools/cielo.f90`, `microfacetas.f90`, `metal.f90`, `vidrio.f90` | Fortran | Programas aparte: patrón de medida del cielo y tablas de los metales rugosos y del vidrio esmerilado |
| `tools/revisor.pas` | Free Pascal | Programa aparte: comprueba y resume un `.edil` sin usar nada del núcleo |
| `crates/geometry` | Rust | Guarda las mallas y ofrece las operaciones del núcleo |
| `crates/scene` | Rust | Entrada segura a la escena del núcleo, materiales, esqueletos y simulación en segundo plano |
| `crates/exchange` | Rust | Importar y exportar glTF, con lector de JSON propio, y los materiales de OBJ |
| `crates/raster` | Rust | Cámara, imagen y reparto del rasterizador entre los hilos |
| `crates/kernels/src` | Rust | Entrada segura al núcleo |
| `crates/pathtrace` | Rust | Guarda los árboles de las mallas y los prepara en segundo plano |
| `crates/ui` | Rust | Entrada segura a los controles del núcleo |
| `crates/platform` | Rust | Ventana, entrada, diálogos y tipografía; hoy, Windows |
| `crates/app` | Rust | Editor y herramienta de consola |

Un módulo nuevo se crea cuando hay código que ponerle, no antes.

### Decisiones tempranas

Son difíciles de añadir después porque afectan a todo.

- **Deshacer y rehacer: resuelto.** Cada paso guarda la escena completa; lo que no cambia se comparte. Se conservan 200 pasos y hasta 512 MB.
- **Identificadores estables: resuelto.** Los objetos se referencian por identificador.
- **Formato versionado: resuelto.** `.edil` va por bloques con CRC-32, ignora los que no conoce, lee los archivos de la versión 1 y se guarda sin arriesgar el archivo anterior. Falta la carga parcial.
- **Grafo de dependencias: pendiente.** Los nodos de un material no lo necesitan, porque no salen de su objeto. Hará falta para animar propiedades que dependan de otras.
- **Automatización.** Sin Python, los usuarios necesitan otra vía. Candidato principal: extensiones WebAssembly sobre una API estable, por aislamiento y por admitir varios lenguajes. Decisión pendiente.
- **Licencia.** Decidida: GPL, versión 3 o posterior. Quien distribuya Edilpir, o algo hecho con su código, debe ofrecer también el código fuente con la misma licencia.

### Interfaz

Se busca la comodidad de los programas profesionales, con diseño propio. Todo se dibuja por CPU, incluidos los iconos: no hay ningún archivo de imagen.

- **Una acción se escribe una vez.** Su nombre, su dibujo, su atajo y lo que hace están en una sola lista. De ella salen los menús, el del botón derecho y el buscador, así que no pueden contradecirse. Las barras las toman también de ahí.
- **Con un menú abierto, lo de debajo no ve el ratón.** Pulsar fuera solo lo cierra.
- **Las pruebas usan los controles por su nombre**, no por su posición: buscan dónde se ha dibujado «Cubo» y pulsan ahí. Se puede mover un botón sin romperlas.
- **Todo arrastre es un solo paso de deshacer**, también el de una flecha de la vista. Agarrarla sin arrastrar cuenta como un clic normal.
- **Vista ortográfica: resuelto** en la revisión 17. Es un teleobjetivo: la misma cámara 256 veces más lejos, con los márgenes de profundidad ajustados. En la prueba, lo más cercano y lo más lejano de lo encuadrado se apartan menos de medio píxel de unas paralelas perfectas.
- **Cuatro vistas: resuelto** en la revisión 18. El editor trabaja siempre con una, la que está bajo el ratón, y las otras esperan aparte: al pasar a otra se intercambian su cámara, su sitio y su imagen. Así ninguna herramienta tiene que saber que hay varias. Solo se vuelven a dibujar las que cambian.
- **Falta** poder elegir otros repartos y sacar una vista a otra ventana.

### Sólidos

Unir, restar y dejar lo común trabajan sobre las mallas, no sobre superficies exactas.

- Cada triángulo se corta por donde lo atraviesan los del otro cuerpo. Cada trozo se conserva o no según cuántas veces lo rodea el otro cuerpo, y los trozos de una misma cara se vuelven a juntar: dos cubos unidos dan 12 caras, no decenas de triángulos.
- Las cuentas van en doble precisión con un margen de una millonésima del tamaño. Donde dos caras coinciden queda una sola.
- El redondeo deja a veces rendijas sin anchura o láminas sin grosor, y se cierran o se funden con su vecina. Si aun así queda una arista abierta, se aparta el segundo cuerpo una distancia que no se nota y se repite, hasta cuatro veces.
- En más de 150 000 operaciones al azar encadenadas, la mitad con cuerpos que se tocan a ras, ninguna dejó aristas abiertas ni un volumen equivocado.
- En mallas de cientos de miles de caras puede quedar alguna arista con más de dos caras. No se nota, salvo al biselarla.

**Sin aplicar: resuelto** en la revisión 22. La pieza guarda a quién corta y cómo, y no al revés: así un objeto admite muchas, y borrar, copiar o soltar una no obliga a tocar a los demás.

- El documento nunca cambia. El resultado se calcula sobre la copia de la escena que se enseña, como la física, y se guarda mientras no se mueva nada de lo que lo determina.
- Una pieza puede tener las suyas: se resuelve primero la más alejada. Si se cortan en círculo, no se aplica ninguna.
- De una pieza solo se ven sus esquinas y su silueta, por encima de todo, y se elige pulsando en ellas.
- En el archivo es un bloque `SOLI` que las versiones anteriores se saltan.
- La física usa la malla sin cortar.

### Nodos de los materiales

Un material puede calcularse con hasta 48 nodos: ruido, celdas, ondas, ladrillos, degradados, mezclas y cuentas, conectados a color, rugosidad, metal, emisión, vidrio y relieve.

- **Se guardan ya en orden.** Cada nodo solo usa los anteriores y el último es el resultado. Así no puede haber círculos, y calcularlos es recorrer la lista una vez. Al conectar, el panel la reordena.
- **Todos dan tres números**: un color, un sitio, o tres veces la misma cantidad. Se puede conectar cualquier salida con cualquier entrada.
- **Se calcula solo lo que hace falta.** La vista pide el color; el render, además, el resto; y el relieve, aparte, porque se mide en tres puntos.
- **Nada absurdo llega al render.** Las salidas se limitan a su rango, y una división por cero da cero. Se prueba con miles de grafos al azar y valores extremos.
- Un material sin nodos no pasa por nada de esto: da la misma imagen que antes y tarda lo mismo.
- En el archivo es un bloque `NODO` que las versiones anteriores se saltan. El revisor en Pascal lo comprueba por su cuenta.
- **Falta** agrupar nodos, animar sus valores y ver el relieve en la vista de trabajo.

### Física

Sigue la dinámica basada en posiciones (XPBD) con 480 pasos por segundo. En cada paso todo avanza por su cuenta, se corrigen las posiciones para que los hilos no se estiren y los cuerpos no se atraviesen, y la velocidad sale de lo que se ha movido cada cosa.

- Los hilos de una tela se recorren de ida y vuelta en cada paso. Con un solo sentido la corrección no es simétrica y la tela ganaba energía de la nada: se agitaba incluso en caída libre.
- El mismo comienzo da siempre el mismo resultado, bit a bit, con uno o con muchos hilos. Lo que se corrige se reparte en grupos en los que nada mueve lo mismo que otra cosa, y esos grupos salen de los datos, no de los hilos que haya.
- Los choques entre cuerpos se reparten por niveles que respetan el orden, y dan lo mismo que haciéndolos de uno en uno. Con los grupos que usan las telas, más cortos, una torre de cajas se caía: el peso tardaba demasiado en llegar abajo.
- Mientras calcula, lo que mide menos de 1e-38 cuenta como cero. El procesador tarda cien veces más con esos números, y se iba en ellos casi un tercio del tiempo de una tela.
- El documento no guarda lo simulado. Solo guarda los ajustes, en un bloque `FISI` que las versiones anteriores se saltan.

### Convenciones

Sistema de coordenadas diestro, eje Y hacia arriba. Caras frontales en sentido antihorario.

## 6. Aprovechamiento del hardware

- Las instrucciones disponibles se detectan al ejecutar; nunca se suponen.
- Datos contiguos y organizados según cómo se recorren.
- Trabajo dividido en bloques que caben en caché.
- Búferes reutilizados entre fotogramas.
- El resultado no depende del número de hilos.

## 7. Metas medibles de la 0.1

Equipo de referencia: Intel Core i5-10400 (6 núcleos, 12 hilos), 15,8 GB de RAM, gráficos integrados UHD 630, Windows 11.

| Medida | Meta | Antes de optimizar | Ahora (28-12-2026) |
|---|---|---|---|
| 1 M de triángulos a 1080p, ambas caras | ≥ 30 FPS | 38 FPS | 98 FPS |
| 1 M de triángulos a 1080p, solo frontales | ≥ 30 FPS | 63 FPS | 146 FPS |
| 4 M de triángulos a 1080p, ambas caras | Sin fijar | 16 FPS | 44 FPS |
| Path tracing a 720p, escena de ejemplo | Sin fijar | 49 M muestras/s | 34 M muestras/s, con vidrio, texturas, muestreo de lámparas y atmósfera |
| Ruido a igual tiempo con una lámpara pequeña (varianza) | Sin fijar | 1 | Unas 50 veces menor |
| Ruido a igual tiempo en la escena de ejemplo (varianza) | Sin fijar | 1 | Un 20 % menor |
| Path tracing a 720p, 1 M de triángulos | Sin fijar | 17 a 20 M muestras/s | 34 M muestras/s |
| Preparar el BVH de 1 M de triángulos | Sin fijar | 0,20 a 0,26 s | 0,10 a 0,11 s |
| Preparar el BVH de 9 M de triángulos | Sin fijar | 1,9 a 2,2 s | 1,0 a 1,1 s |
| Reducción de ruido a 720p | Sin fijar | 57 a 62 ms | 34 a 40 ms |
| Colocar 50 000 objetos en el render | Sin fijar | 35 a 37 ms | 24 a 30 ms |
| Preparar una lámpara de 1 M de triángulos | Sin fijar | 37 a 55 ms | 19 a 22 ms |
| Relieve de ruido en 263 000 vértices | Sin fijar | No existía | 31 ms |
| Recalcular el cielo al mover el sol | Sin fijar | 85 ms | 0,7 ms |
| Recalcular el cielo al cambiar la bruma | Sin fijar | 85 ms | 15 ms |
| Error mayor del cielo con el sol en el horizonte | Sin fijar | 22,6 % | 0,7 % |
| Editor con 10 000 objetos, por fotograma | < 33 ms | No terminaba de crearlos | 6 a 8 ms |
| Editor con 50 000 objetos, por fotograma | < 33 ms | No terminaba de crearlos | 17 a 18 ms |
| Fotograma más largo mientras se prepara el render, 1 M de triángulos | Sin fijar | 42 a 57 ms | 24 ms |
| Fotograma más largo mientras se prepara el render, 9 M de triángulos | Sin fijar | 129 a 321 ms | 32 ms |
| Extruir todas las caras de una malla de 20 000, por fotograma | Sin fijar | 16 ms | 8 ms |
| Mover una malla de 245 000 caras en modo edición, por fotograma | Sin fijar | 127 ms | 33 a 35 ms |
| Mover una malla de 980 000 caras en modo edición, por fotograma | Sin fijar | No se podía | 105 a 113 ms |
| Insertar caras en todas las de la malla de 245 000, por fotograma | Sin fijar | 422 ms | 101 a 133 ms |
| Unir dos cuerpos de 20 000 caras | Sin fijar | 60 ms | 15 ms |
| Unir dos cuerpos de 245 000 caras | Sin fijar | 3,3 s | 0,16 s |
| Abrir un OBJ de 500 000 caras | Sin fijar | 262 ms | 71 a 75 ms |
| Guardar un OBJ de 500 000 caras | Sin fijar | 261 ms | 93 a 96 ms |
| Abrir un GLB de 500 000 caras | Sin fijar | 138 ms | 85 ms |
| Luz que devuelve un metal del todo rugoso | 100 % | 31 % | Más del 98 % |
| Luz que conserva una bola de vidrio de rugosidad 0,4 | 100 % | Más del 93 % | Más del 98 % |
| Extruir la malla de 245 000 caras, solo la operación | Sin fijar | 501 ms | 29 ms |
| Biselar 5000 aristas de esa malla | Sin fijar | 411 ms | 40 ms |
| Repartir la imagen por trozos en esa malla | Sin fijar | 1413 ms | 88 ms |
| Exportar 101 imágenes de 1080p con una muestra | Sin fijar | 82 s | 24 s |
| Esculpir una malla de 90 000 triángulos, por fotograma | < 33 ms | No existía | 5 ms |
| Esculpir una malla de 1 M de triángulos, por fotograma | < 33 ms | No existía | 15 a 17 ms |
| Lo mismo creando detalle, 90 000 triángulos | < 33 ms | 9 a 10 ms | 6 a 8 ms |
| Lo mismo creando detalle, 1 M de triángulos | < 33 ms | 53 a 61 ms | 23 a 27 ms |
| Posar 20 huesos, 90 000 triángulos, por fotograma | < 33 ms | No existía | 6 ms |
| Posar 20 huesos, 1 M de triángulos, por fotograma | < 33 ms | No existía | 23 ms |
| Repartir 1 M de triángulos entre 20 huesos, al crearlos | Sin fijar | No existía | 442 ms |
| Pintar pesos en 1 M de triángulos, por fotograma | < 33 ms | 94 ms | 33 a 37 ms |
| 200 pinceladas de pesos en 1 M de triángulos, en el historial | Sin fijar | 516 MB, y perdía los pasos más antiguos | 170 MB con todos |
| Simular una tela de 10 000 vértices, por fotograma | Sin fijar | 72 a 83 ms | 12 a 14 ms; 49 ms con un hilo |
| Simular 200 cajas que caen y se amontonan, por fotograma | Sin fijar | 59 a 81 ms | 12 a 19 ms; 44 a 66 ms con un hilo |
| 200 pasos de historial con 1000 objetos | Sin fijar | 23 MB | 1 MB |
| RAM con la escena de ejemplo | < 100 MB | 26 a 28 MB | 29 MB; 113 MB con el render en vivo |
| RAM con 1 M de triángulos | Sin fijar | Sin medir | 80 MB; 225 MB con el render en vivo |
| RAM con 4 M de triángulos | Sin fijar | Sin medir | 200 MB; 539 MB con el render en vivo |
| Inicio, hasta ver la ventana | < 500 ms | 29 a 42 ms, el primer visor | 70 a 95 ms; 400 ms la primera vez |
| CPU en reposo | 0 % | 0 ms en 1 s | 0 ms en 1 s |
| Tamaño del ejecutable | < 10 MB | 0,5 MB | 2,8 MB |

Cómo leer estos datos:

- Las filas de escultura, esqueletos, path tracing, cielo, edición, sólidos, archivos y tamaño se han medido en la fecha indicada con la revisión 20. Las demás vienen de la revisión anterior.
- Las cuatro filas que van desde la reducción de ruido hasta el relieve son de la revisión 21, con otro programa pesado abierto y el equipo en modo de ahorro. En las tres primeras, el antes y el ahora se midieron alternando los dos programas en esas mismas condiciones, así que sirven para compararlos entre sí, no con las demás filas.
- La RAM es la memoria física del proceso, medida en la ventana real de 1440 × 900.
- Los FPS son medianas y miden solo el rasterizado de un toro con color plano, sin interfaz ni copia a la ventana.
- Una muestra es un camino completo desde un píxel, con hasta 8 rebotes.
- El muestreo directo de lámparas baja las muestras por segundo, porque cada rebote puede lanzar un rayo más, pero cada muestra trae menos ruido. Por eso se compara el ruido a igual tiempo.
- Los mapas de relieve, rugosidad y metal no restan velocidad a los materiales que no los usan: se comparó el mismo programa con y sin ellos.
- Entre ejecuciones hay variaciones de hasta un 15 %.
- El programa hace aún mucho menos que Blender. Estas cifras **no son una comparación** con él.

Límites conocidos:

- Una malla de 9 M de triángulos ocupa 1,3 GB con el render preparado.
- Modelar sobre cientos de miles de caras a la vez roza la fluidez. Con 245 000 seleccionadas, mover o extruir tarda unos 35 ms por fotograma, e insertar, que deja 1,2 millones de caras, de 100 a 130. Con 980 000, que es casi el tope de un millón, mover tarda unos 110 ms e insertar unos 400. Con una imagen puesta insertar tarda más, porque hay que repartirla de nuevo en cada fotograma.
- Con el sol ya puesto, el color del cielo se aparta del patrón un 1,6 % de media y hasta un 6,6 %.
- Los huesos deforman con mezcla lineal: los giros muy grandes estrechan la articulación. El reparto automático puede dejar pequeñas abolladuras en axilas e ingles, que se corrigen pintando.
- Pintar pesos con un millón de triángulos se queda en el límite de la meta de 33 ms por fotograma.
- La física va entre 3,5 y 4 veces más rápido con 12 hilos que con uno, y casi no gana de 6 a 12. A 24 fotogramas por segundo alcanza el tiempo real con telas de 10 000 vértices o 200 cuerpos, no con escenas mucho mayores.
- La reducción de ruido solo va entre 4 y 5 veces más rápido con 12 hilos que con uno. Lo más probable es que la limite el ancho de banda de memoria.

## 8. Calidad

- `edilpir-stress` prueba escenas enormes, uso aleatorio y archivos dañados. Cada fallo que encuentra se corrige y, si es posible, queda cubierto por una prueba automática.
- El revisor en Pascal y el lector principal se comparan con archivos a los que se cambian datos y se les rehace el CRC, para que solo se note leyendo lo que dicen. En más de 60 000 archivos coincidieron siempre en cuáles valen.
- El cielo se compara con un patrón escrito aparte en Fortran, en doble precisión y con muchos más pasos, para ocho alturas del sol y brumas. Los metales rugosos y el vidrio esmerilado se comprueban con una esfera dentro de un horno: tiene que devolver toda la luz que recibe. La tabla del vidrio se comparó, entre sus puntos, con la cuenta exacta: se aparta un 0,2 a un 0,6 % de media y, con índices casi iguales a 1 y mirando al ras, hasta un 9 %.
- Las pruebas cubren sobre todo lo que falla en silencio: cobertura exacta de píxeles, recorte, concurrencia y archivos dañados.
- Los `.glb` exportados se comprueban con un verificador propio de la especificación de glTF 2.0, independiente del importador.
- La importación de esqueletos se comprueba contra la fórmula de la norma con un esqueleto hecho a la manera de otros programas (ejes propios, escala de 0,01, huesos sin orden). Aún no se ha probado con archivos reales de otros programas.
- La física se comprueba con casos de resultado conocido: caída libre, rebote, una caja en una cuesta, una torre que se tiene en pie, una tela que no se estira ni atraviesa y un globo que conserva su volumen. Otra prueba exige el mismo resultado, bit a bit, con 1, 3 y 12 hilos.
- Una comparación con otro programa exige la misma escena, resolución, calidad y equipo, y publicar el método.

## 9. Hoja de ruta

### 0.1: ver y mover

- [x] Planificador de tareas
- [x] Ventana nativa en Windows
- [x] Rasterizador por CPU
- [x] Cámara orbital
- [x] Importación OBJ
- [x] Benchmarks
- [x] Escena con varios objetos y transformaciones
- [x] Selección y movimiento de objetos
- [x] Deshacer y rehacer
- [x] Guardar y abrir proyectos
- [x] Path tracing por CPU con reducción de ruido
- [x] Interfaz con paneles
- [x] Primitivas y subdivisión

Completa en su primera versión. Falta el uso real para pulirla.

### 0.2: modelar

- [x] Mallas de polígonos, no solo triángulos
- [x] Edición de vértices, aristas y caras
- [x] Extruir, insertar, biselar, corte en bucle, crear caras, fusionar y borrar
- [x] Render en vivo preparado en segundo plano
- [x] Selección por recuadro y de varios objetos
- [x] Escribir valores en los campos y al transformar
- [x] Bisel redondeado con varios segmentos
- [x] Corte recto (cuchillo)
- [x] Modificadores no destructivos: espejo, suavizado y repetición
- [x] Unir, restar y cortar sólidos, también sin aplicarlos
- [x] Más modificadores: redondear, dar grosor, torcer, afinar, doblar, relieve y copiar en corona
- [ ] Ventana en Linux

### 0.3: dar aspecto

- [x] Texturas sin UV: imágenes PNG y JPEG, cuadros y ruido
- [x] Vidrio liso y esmerilado
- [x] Coordenadas UV: reparto automático y ajuste a mano
- [x] Texturas en la vista de trabajo
- [x] Luces de área muestreadas directamente
- [x] Modelo de cielo con dispersión de la luz en la atmósfera
- [x] Importar y exportar glTF y OBJ con materiales
- [x] Mapas de relieve, rugosidad y metal

### 0.4: dar vida

- [x] Línea de tiempo y claves de objetos y cámara
- [x] Exportar la animación como secuencia de imágenes
- [x] Animación de objetos en glTF
- [x] Escultura: inflar, suavizar, arrastrar, aplanar y pellizcar, con simetría
- [x] Pinceles de capas y de surco
- [x] Escultura con detalle que se crea bajo el pincel
- [x] Curvas de animación editables
- [x] Matemáticas y geometría en el núcleo en Zig
- [x] Rasterizador en el núcleo en Zig
- [x] Esqueletos: huesos, posturas, claves y exportación a glTF
- [x] Formato `.edil` e imágenes en el núcleo en Zig
- [x] Escena e historial en el núcleo en Zig
- [x] Retocar a mano el reparto de la malla entre huesos
- [x] Importar esqueletos de glTF
- [x] Física: telas, cuerpos rígidos, obstáculos animados y viento
- [x] Cámara, herramientas y selección del editor en el núcleo en Zig
- [x] Física en varios hilos
- [x] Reparto entre hilos y panel de animación en el núcleo en Zig
- [x] BVH y todos los paneles en el núcleo en Zig
- [x] Menús, buscador, iconos, asas en la vista, bola de ejes y panel con secciones, ojos y nombres
- [x] Vista ortográfica
- [x] Cuatro vistas a la vez
- [x] Sólidos, cielo y OBJ en el núcleo en Zig
- [x] Organización del render en el núcleo en Zig
- [x] Pinceladas, pesos y huesos en el núcleo en Zig
- [x] Nodos de los materiales
- [ ] Resto del editor y ventana en el núcleo en Zig

### Después

El orden se decidirá según el uso real: pelo y partículas, macOS y ARM64 optimizado, extensiones, composición y vídeo.

El **CAD** se tratará casi como otro producto. Necesita un núcleo de sólidos exactos (B-rep) y un solucionador de restricciones, muy distintos de las mallas.

## 10. Fuera de alcance por ahora

CAD, vídeo, composición, fluidos y aceleración por GPU. Son parte de la visión, pero no se empieza ninguno hasta que modelar y renderizar funcione bien.

## 11. Riesgos

| Riesgo | Respuesta |
|---|---|
| Alcance inabarcable | Versiones pequeñas y completas; lista explícita de exclusiones |
| Errores de memoria al pasar el núcleo de Rust a Zig | Un módulo cada vez, con las mismas pruebas; estrés y archivos dañados en cada paso |
| Coste de mantener varios lenguajes | Zig como único compilador nativo adicional; fronteras pequeñas |
| Límites de la CPU frente a la GPU en escenas grandes | Medir pronto; nivel de detalle; GPU opcional |
| Reinventar demasiado | Construir lo que diferencia; justificar el resto |

## 12. Cambios respecto a la primera versión

| Antes | Ahora | Motivo |
|---|---|---|
| Competir con cuatro programas a la vez | Una identidad inicial concreta | Permite acabar algo y demostrarlo |
| Seis lenguajes posibles, sin papeles definidos | Zig, Rust, C, Fortran, ensamblador y Free Pascal, con papeles concretos | Multilenguaje sin complejidad innecesaria |
| Rust en la base del programa | Zig como núcleo, por módulos (desde la revisión 8) | Decisión del autor; el rendimiento es equivalente |
| Sin dependencia de GPU | Lo mismo, admitiendo GPU opcional futura | Coherente con aprovechar el hardware |
| Interfaz en la fase 4 | Ventana y visor desde el primer día | No se puede probar el modelado a ciegas |
| Fases por subsistema | Versiones completas de principio a fin | Cada etapa se puede usar |
| Sin mención a deshacer, dependencias, licencia ni automatización | Decisiones tempranas explícitas | Son caras de añadir después |
| CAD junto al resto | Aplazado y separado | Requiere otro núcleo geométrico |
| Árbol de directorios completo | Módulos según se necesitan | Evita carpetas vacías |
