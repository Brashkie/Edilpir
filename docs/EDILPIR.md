# Edilpir: documento maestro

**Create without limits.**

Revisión 42, enero de 2027. La sección 12 resume qué cambió respecto a la primera versión y por qué.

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
5. **La herramienta se elige midiendo.** Lo que más tarda se escribe de varias maneras, se mide y se queda la más rápida.
6. **Modularidad.** Cada subsistema se compila, prueba y sustituye por separado.
7. **Siempre hay algo que funciona.** Cada versión es un programa utilizable de principio a fin, aunque sea pequeño.

## 3. El núcleo

Edilpir es un **núcleo** de cálculo rodeado de piezas pequeñas. El núcleo contiene la escena, el historial, las mallas, la animación, la física, los dos dibujantes (vista de trabajo y render), los controles de la interfaz y los formatos de archivo. Fuera quedan la ventana, el documento abierto y el reparto de órdenes, que van entrando en él por partes.

- **Cada módulo se cambia cuando el nuevo pasa las mismas pruebas y no es más lento.** Hasta entonces sigue el anterior, para que siempre haya un programa que funciona.
- **Lo que más tarda se decide con una regla**: se escribe de varias maneras, se mide y se queda la más rápida. Lo que se ha aprendido es que el método pesa mucho más que la herramienta: cambiarlo ha dado un 40 % donde lo demás daba un 9.
- **Los datos no se copian al cruzar de una pieza a otra**, y se cruza por grupos grandes, nunca por elemento.
- Hay una versión para cualquier procesador de 64 bits y otra para los que tienen AVX2. Se elige al arrancar y las pruebas comprueban que las dos dan lo mismo.

### Lo último

En la revisión 28 llegó la ventana para Linux, también sin bibliotecas. Edilpir habla directamente el protocolo X11 (con Wayland, a través de XWayland), dibuja la letra a partir de los archivos TrueType del sistema y tiene sus propios diálogos.

En la revisión 42 llegan:

- **Elegir como se modela**: bucles y anillos con doble clic, crecer, encoger, invertir y la pieza entera.
- **Influencia suave**: lo que se mueve se lleva lo de alrededor, hasta donde diga la rueda, sin saltar a otra pieza ni al dedo de al lado.
- **Arreglar mallas**: relajar, dar la vuelta a las caras, ponerlas todas hacia fuera y separar unas cuantas en otro objeto.
- **Dejar caer** objetos sobre lo que tengan debajo, y **ceñir** uno a la superficie de otro.
- **Dos pinceles más**: raspar y torcer.
- **Rehacer la malla ya no pide un objeto cerrado**, conserva la imagen y no pierde las paredes finas. **Reducir** es entre un 10 y un 45 % más rápido.

En la revisión 41 llegaron:

- **Comportamientos con nodos**: «cuando pase esto → haz aquello», sin programar y sin instalar nada. Hay 27 nodos y seis recetas hechas.
- **Scripts en Fortran**, con los mismos colores, ayuda y errores en su línea que los demás.
- **Los scripts y la física se entienden**: mover un objeto le da velocidad, y las copias caen y chocan.
- **Menos ruido en el render.** Las muestras se reparten mejor y el filtro mide cuánto ruido queda en cada punto, así que ya no emborrona lo que está limpio. En la escena de ejemplo, 16 muestras quedan más cerca de la imagen final que antes 256.
- **Mallas más ligeras o más limpias**: reducir triángulos conservando la forma y la imagen, y rehacer la malla con cuadrados iguales, que de paso funde lo que se atraviesa. Un millón de triángulos se reduce en menos de medio segundo.
- **Puentes** entre dos bordes en modo edición, y seis formas nuevas: cápsula, tubo hueco, muelle, engranaje, escalera y terreno.
- **Juego más ligero** en escenas grandes: andar sobre un millón de triángulos cuesta 27 veces menos, y de las sombras solo se rehace lo que cambia.

En la revisión 40 llegaron:

- **Scripts** en C, Zig y ensamblador, con su editor dentro del programa: colores, ayuda de cada función y los errores en su línea. Corren aparte, así que un fallo no cierra nada.
- **El personaje anda**: mueve piernas y brazos al ritmo de sus pasos, esté hecho de piezas o con huesos.
- **Pisa las telas y nada en los líquidos**, y hay un papel nuevo, **Agua**.
- **Más ligero**: el programa baja de 9,4 a 8,3 MB, la pantalla de inicio, de 81 a 46 MB, y el juego se ve más nítido con la misma fluidez.

En la revisión 39 llegaron:

- **Jugar.** Con F5 se anda por la escena con el teclado y el ratón, con la física en marcha. Con una página del panel, un objeto pasa a ser moneda, plataforma, trampolín, peligro o meta, sin programar.
- **Vista de materiales**, con cielo, sombras, reflejos y cristal mientras se trabaja, y una **biblioteca** de 45 materiales más los propios.
- **Grupos y jerarquías**, copiar y pegar entre proyectos, y un menú en círculo alrededor del ratón (W).
- **Pantalla de inicio** con los últimos proyectos y ocho maneras de empezar, y **copias automáticas** que se ofrecen si el programa se cierra de golpe.
- **Temas y preferencias.**

En la revisión 38 llegaron:

- **Vídeos AV1**, de 8 y de 10 bits, el formato que usan hoy muchas páginas de vídeo.
- **H.264 entrelazado**, el de cámaras antiguas y televisión. Al mostrarlo se quitan los dientes de peine que deja lo que se mueve.
- **El fotograma siguiente se prepara por adelantado** al reproducir, mientras se dibuja el actual, para que el 4K tenga más margen.

En la revisión 37 llegó el **sonido Opus y Vorbis**: los vídeos `.webm` ya no entran mudos, y se abren archivos `.ogg` y `.opus`.

En la revisión 36 llegaron:

- **Vídeos VP9**, de 8 y de 10 bits, y los archivos `.webm` y `.mkv`.
- **H.264 de 10 bits y sin pérdida.**
- **H.265 en 4K casi tres veces más rápido**: un fotograma de 10 bits baja de unos 80 a unos 30 ms.
- **Montones grandes de cubos más rápidos**: con 4096, de 119 a unos 75 ms por fotograma, y el peor momento de 205 a 110.

En la revisión 35 llegaron:

- **Exportar en `.mp4`**, con sonido: ocupa mucho menos que el AVI y se abre en móviles y navegadores.
- **Vídeos H.265 (HEVC)**, los que graban muchos móviles, de 8 y de 10 bits. Los HDR se pasan a los colores de una pantalla normal.
- **Siluetas que siguen a la cámara**: en el render se desenfocan con la lente y se ven a través de los cristales.
- **Aros y otras piezas con hueco más rápidos**: mil aros amontonados bajan de 74 a 48 ms por fotograma.
- **Agua que no gana energía** al caer de alto: ya no salen gotas sueltas despedidas.

En la revisión 34 llegaron:

- **Vídeos `.mp4`, `.mov` y `.m4v`** en el montaje, con su sonido y sin convertirlos antes. También el sonido `.m4a`.
- **Composición animada**: cada nodo tiene sus claves. Además admite imágenes, vídeos y títulos del montaje, y separa objetos.
- **Montones de copias unas cuatro veces más rápidos** con cubos y diez con bolas. Las piezas con hueco, como los aros, siguen igual.
- **Lonas que no ceden de más**: con mucha agua encima se estiran un 1,3 %, y antes un 16 %.

En la revisión 33 llegaron:

- **Composición por nodos**: 18 nodos que cambian la imagen entera después de calcularla, y nueve aspectos hechos.
- **Claves en el montaje**: opacidad, sitio, tamaño y color de cada cosa, con sus curvas.
- **Sonidos en MP3 y FLAC**, además de WAV.
- Dos arreglos: las pendientes puestas a mano en las curvas de materiales y luz no se guardaban, y al elegir algo del montaje se abría a veces uno de sus controles.

En la revisión 32 llegaron:

- **Montaje de vídeo**: imágenes, vídeos, títulos y colores encima de la escena, que se mueven, recortan, parten y funden en la línea de tiempo.
- **El agua y las telas se empujan**: una lona sujeta se comba y recoge el agua, y una tela suelta flota.
- **Choques entre cuerpos entre dos y casi tres veces más rápidos** con cientos de copias.
- **GIF sin sombras**: lo que se desvanecía dejaba un rastro muy tenue que ya no queda.

En la revisión 31 llegaron:

- **Clones que caen y chocan** uno a uno, y los fijos hacen de obstáculo aunque se muevan.
- **Líquidos**: agua, miel o un grifo que mana, que puede moverse. El viento se lleva lo que salpica. Llenan lo que los contiene y hacen flotar lo que pesa menos.
- **Sonido**: las grabaciones se ven en la línea de tiempo, se recortan, se parten y se funden, se oyen al reproducir y van en el vídeo.
- **Curvas para las claves de materiales, luz y lente.**
- **El acabado de la imagen se ve también al trabajar**, sin esperar al render.
- **Memoria del render en vivo**: con mallas que cambian en cada fotograma, como una tela o el agua, se guardaban las antiguas y podía pasar de 3 GB. Ya se sueltan.

En la revisión 30 llegaron:

- **Curvas**: tubos, cintas, piezas de torno y perfiles con grosor que se cambian moviendo sus puntos. Los objetos, la cámara y los clones pueden recorrerlas.
- **Romper objetos** en trozos, astillas o ladrillos, que aguantan en su sitio hasta que algo les da.
- **Cámara con lente**: desenfoque según la distancia, y acabado de la imagen con seis puntos de partida.
- **Materiales, luz y lente animados.**
- **Montones más firmes en la física**: un muro de ladrillos sueltos se tiene en pie y se queda quieto. Antes resbalaba poco a poco hasta caerse.

En la revisión 29 llegaron:

- **Clones**: un objeto repetido hasta 20 000 veces, con efectos que se animan solos.
- **Textos con volumen**, hechos con la letra del sistema.
- **Vídeo**: la animación se exporta en AVI o en GIF, además de imagen a imagen.
- **El panel cambia todos los objetos elegidos**, y en cada uno solo lo que se ha tocado.
- **Los campos numéricos con límites muy amplios** ya no saltan al arrastrarlos: cada píxel cambia una cantidad fija.
- **Pruebas automáticas en cada subida**, en Windows y en Linux, donde además se abre la ventana en una pantalla virtual y se guarda su imagen.

## 4. Dependencias externas

Una dependencia se evalúa por rendimiento, memoria, seguridad, licencia, mantenimiento, compatibilidad, necesidad y coste de integración. No se reinventan estándares, protocolos ni servicios del sistema operativo.

Estado actual: **ninguna** aparte de las bibliotecas del sistema.

## 5. Arquitectura

### Existente

| Carpeta | Responsabilidad |
|---|---|
| `crates/kernels` | El núcleo |
| `crates/math` | Tipos y sumas de vectores |
| `crates/geometry` | Guarda las mallas y ofrece las operaciones del núcleo |
| `crates/scene` | Escena, materiales, esqueletos y simulación en segundo plano |
| `crates/exchange` | Importar y exportar glTF y los materiales de OBJ |
| `crates/raster` | Cámara, imagen y reparto de la vista de trabajo entre los hilos |
| `crates/pathtrace` | Guarda los árboles de las mallas y los prepara en segundo plano |
| `crates/ui` | Entrada a los controles del núcleo |
| `crates/platform` | Ventana, entrada y tipografía, para Windows y para X11 |
| `crates/app` | Editor y herramienta de consola |
| `tools` | Programas aparte: revisor de proyectos y patrones de medida |

Un módulo nuevo se crea cuando hay código que ponerle, no antes.

### Decisiones tempranas

Son difíciles de añadir después porque afectan a todo.

- **Deshacer y rehacer: resuelto.** Cada paso guarda la escena completa; lo que no cambia se comparte. Se conservan 200 pasos y hasta 512 MB.
- **Identificadores estables: resuelto.** Los objetos se referencian por identificador.
- **Formato versionado: resuelto.** `.edil` va por bloques con CRC-32, ignora los que no conoce, lee los archivos de la versión 1 y se guarda sin arriesgar el archivo anterior. Falta la carga parcial.
- **Grafo de dependencias: pendiente.** Los nodos de un material no lo necesitan, porque no salen de su objeto. Hará falta para animar propiedades que dependan de otras.
- **Automatización.** Hace falta una manera de que los usuarios añadan lo suyo. Será con scripts que corren en un proceso aparte, sobre una API estable. El plan está en «Modo de juego y scripts», en la sección 9.
- **Licencia.** Decidida: GPL, versión 3 o posterior. Quien distribuya Edilpir, o algo hecho con su código, debe ofrecer también el código fuente con la misma licencia.

### Interfaz

Se busca la comodidad de los programas profesionales, con diseño propio. Todo se dibuja por CPU, incluidos los iconos: no hay ningún archivo de imagen.

- **Una acción se escribe una vez.** Su nombre, su dibujo, su atajo y lo que hace están en una sola lista. De ella salen los menús, el del botón derecho y el buscador, así que no pueden contradecirse. Las barras las toman también de ahí.
- **Con un menú abierto, lo de debajo no ve el ratón.** Pulsar fuera solo lo cierra.
- **Las pruebas usan los controles por su nombre**, no por su posición: buscan dónde se ha dibujado «Cubo» y pulsan ahí. Se puede mover un botón sin romperlas.
- **Todo arrastre es un solo paso de deshacer**, también el de una flecha de la vista. Agarrarla sin arrastrar cuenta como un clic normal.
- **Vista ortográfica: resuelto** en la revisión 17. Es un teleobjetivo: la misma cámara 256 veces más lejos, con los márgenes de profundidad ajustados. En la prueba, lo más cercano y lo más lejano de lo encuadrado se apartan menos de medio píxel de unas paralelas perfectas.
- **Cuatro vistas: resuelto** en la revisión 18. El editor trabaja siempre con una, la que está bajo el ratón, y las otras esperan aparte: al pasar a otra se intercambian su cámara, su sitio y su imagen. Así ninguna herramienta tiene que saber que hay varias. Solo se vuelven a dibujar las que cambian.
- **Cuatro maneras de ver la escena: resuelto** en la revisión 39. Alambre, sólido, materiales y render. Primero se averigua qué triángulo hay en cada píxel y luego se ilumina solo eso, así que lo tapado no cuesta. La vista de materiales pone cielo, sombra del sol que se ablanda con la distancia, reflejos de lo que ya está en pantalla, cristal, relieve y lámparas. No sustituye al render: lo que queda fuera de la imagen no se refleja.
- **Suavizar en reposo: resuelto** en la revisión 39. Con todo quieto se promedian hasta 48 imágenes movidas una fracción de píxel. Al tocar algo se vuelve a una sola, para no perder fluidez.
- **Mallas densas en modo edición: resuelto** en la revisión 39. El alambre se funde y los puntos menguan según lo juntas que caigan las aristas en la imagen; antes una malla fina quedaba negra.
- **Biblioteca, temas y preferencias: resuelto** en la revisión 39. Los materiales se arrastran a un objeto y las formas se posan en lo que haya bajo el ratón. Las preferencias se guardan fuera de los proyectos.
- **Jerarquías: resuelto** en la revisión 39. Cada objeto guarda dónde está en el mundo y, aparte, su sitio respecto al padre. Así casi nada del programa tiene que saber que hay padres.
- **No perder nada: resuelto** en la revisión 39. Otro hilo guarda una copia como mucho una vez por minuto, y un archivo bloqueado dice si el programa sigue abierto: si no lo está y la copia sigue ahí, es que se cerró de golpe.
- **Menú en círculo: resuelto** en la revisión 39. Cada acción está siempre en la misma dirección, para que la mano la aprenda.
- **Falta** poder elegir otros repartos y sacar una vista a otra ventana.

### Sólidos

Unir, restar y dejar lo común trabajan sobre las mallas, no sobre superficies exactas.

- Cada triángulo se corta por donde lo atraviesan los del otro cuerpo. Cada trozo se conserva o no según cuántas veces lo rodea el otro cuerpo, y los trozos de una misma cara se vuelven a juntar: dos cubos unidos dan 12 caras, no decenas de triángulos.
- Las cuentas van en doble precisión con un margen de una millonésima del tamaño. Donde dos caras coinciden queda una sola.
- El redondeo deja a veces rendijas sin anchura o láminas sin grosor, y se cierran o se funden con su vecina. Si aun así queda una arista abierta, se aparta el segundo cuerpo una distancia que no se nota y se repite, hasta cuatro veces.
- En más de 150 000 operaciones al azar encadenadas, la mitad con cuerpos que se tocan a ras, ninguna dejó aristas abiertas ni un volumen equivocado.
- En mallas de cientos de miles de caras puede quedar alguna arista con más de dos caras. No se nota, salvo al biselarla.

**Reducir: resuelto** en la revisión 41. Se junta cada vez la arista que menos aparta la superficie de sus planos (cuádricas de error). No se ordenan: van a cubetas según los primeros bits de su coste, así que poner y sacar una cuesta siempre lo mismo. Con mallas grandes, los puntos se ordenan por cercanía y cada hilo junta aristas solo dentro de su zona; las zonas se corren en cada vuelta y todas paran en el mismo coste. Queda tan parecida como con un solo hilo (menos de un 0,5 % de volumen de diferencia al dejar una de cada 50) y no depende de cuántos hay. En la última vuelta cada zona quita justo lo que le toca: acabarlo con un solo hilo obligaba a valorar de nuevo la malla entera.

**Rehacer la malla: resuelto** en la revisión 41. Se lanzan rayos por una rejilla en las tres direcciones y cada casilla que cruza la superficie da un punto, el que mejor encaja con los planos que la cortan: por eso se conservan las esquinas vivas. Contar cuántas veces se entra y se sale funde los cuerpos que se atraviesan.

Desde la revisión 42:

- **Agujeros.** Si alguna arista no tiene dos caras, lo de dentro es lo que la superficie rodea más que menos: se suma el ángulo con que se ve cada triángulo, y los grupos lejanos de una vez. Solo se mide donde las tres direcciones no coinciden y, en un tramo sin superficie de por medio, solo en los extremos si están claros. Saber si está cerrada cuesta casi nada: cada arista suma un número al azar en un sentido y lo resta en el otro, y solo si todas se anulan queda cero.
- **Lo fino.** Una pared que cabe entre dos puntos de la rejilla ocupa uno, pero sus vértices se ponen donde están sus dos caras de verdad, aunque caigan en la casilla de al lado. Una lámina torcida en los tres ejes sale hasta la mitad más gruesa, porque va a escalones.
- **Las UV** se toman del sitio más cercano de la malla vieja. Si una cara nueva pisa una costura, sigue el triángulo que tiene en medio, para no encoger en ella la imagen entera.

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
- En el archivo es un bloque `NODO` que las versiones anteriores se saltan. El revisor lo comprueba por su cuenta.
- **Falta** agrupar nodos, animar sus valores y ver el relieve en la vista de trabajo.

### Composición

- Trabaja con la luz sin recortar, entre el cálculo de la imagen y el acabado: lo que deslumbra sigue deslumbrando, y cambiar un nodo no descarta nada de lo calculado.
- Lo que solo mira un punto se hace seguido, por tramos de fila. Lo que mira alrededor (desenfocar, resplandor, mover) espera a tener completa la imagen que recibe.
- Un desenfoque grande se hace en una imagen reducida y se amplía: cuesta casi lo mismo que uno pequeño.
- Los tamaños son partes de la altura de la imagen, para que lo exportado se vea como la vista. Da lo mismo con cualquier número de hilos.
- El panel es el mismo que el de los materiales. Los nodos van en un bloque `COMP`, y sus claves en `COMC`.
- **Las claves van con su nodo**: al añadir, quitar o conectar otros cambia el orden de la lista, y cada uno conserva las suyas.
- **Lo del montaje se dibuja dos veces**, sobre negro y sobre blanco: de la diferencia sale lo que deja ver. Así vale cualquier cosa que el montaje sepa poner.
- **La silueta de un objeto** sale de dibujar la escena a más tamaño anotando de quién es cada punto. Incluye su pelo, sus copias y sus partículas. En el render la mide el propio trazado de rayos, con los mismos caminos que la imagen, y así sigue el desenfoque de la lente y lo que se ve a través de un cristal.

### Pelo

Cualquier objeto puede tener pelo: hasta 200 000, con su largo, peso, mechones, rizos y colores de raíz y punta.

- **El documento solo guarda cómo es**, unos pocos bytes. La malla se hace al enseñar la escena, igual que los sólidos sin aplicar, y se añade detrás como un objeto más con su material. Por eso la vista, el render y la exportación no han tenido que cambiar.
- **Cada pelo tiene su sitio.** Las raíces se reparten con la malla en reposo, triángulo a triángulo, y siguen a la superficie en posturas, telas y animaciones sin saltar de una cara a otra.
- **Dónde crece se guarda como puntos**, igual que la sujeción de las telas, y sobrevive a cambios pequeños de la malla. A través de los modificadores se sigue con las UV, que ya van de cada cara a las que salen de ella.
- **La vista de trabajo usa menos pelos y más gruesos** cuando serían más finos que un píxel. El render usa siempre todos.
- Los colores son nodos: V va de la raíz a la punta y U es un número al azar de cada pelo.
- En el archivo es un bloque `PELO` que las versiones anteriores se saltan.
- **Lo peinado se guarda en unas 2000 guías** repartidas por la piel en reposo: hacia dónde se inclina el pelo de alrededor y cuánto mide. Cada pelo mezcla las cercanas. Así el peinado ocupa lo mismo con 100 pelos que con 200 000, sobrevive a cambiar cuántos hay y a editar la malla, y sigue a las posturas.
- Las guías van en otro bloque, `PEIN`.
- **Se queda atrás al moverse el objeto, sin simular nada.** La punta es un peso en un muelle. Su sitio es una media de aquellos en los que ha estado la raíz, y la media de unas transformaciones es otra transformación: basta calcular una matriz por objeto y fotograma, valga para diez pelos o para cien mil. Se puede saltar a cualquier fotograma, y los pelos largos se mueven más despacio, como un péndulo.
- El viento del mundo lo inclina, con ráfagas que lo recorren.
- **A cambio**, el vaivén sigue las claves del objeto, pero no sus huesos ni la física, y no choca con nada.

### Partículas

Cualquier objeto puede echar partículas: bolas, copos, chispas o copias de otro objeto.

- **No se simulan de fotograma en fotograma.** Cada una hace su camino desde que nace sin saber de las demás, y lo que le pasa depende solo de su número. Se puede saltar a cualquier fotograma y sale lo mismo que llegando a él; no hay nada que calcular antes ni que guardar.
- **Nacen donde estaba el objeto entonces**, siguiendo sus claves: al moverse deja un rastro en vez de arrastrarlas.
- El remolino es un flujo que gira sin acumularse en ningún sitio, así que no las junta en grumos.
- Se ven como el pelo: un objeto más, que solo existe en la escena que se enseña. En el archivo es un bloque `PART` que las versiones anteriores se saltan.
- **Chocan con los obstáculos de la física**, también si se mueven. De cada uno se calcula una vez la distancia a su superficie en los nudos de una reja, exacta cerca y aproximada lejos. Con ella cada partícula sabe cuánto puede avanzar sin tocar nada y no vuelve a mirar hasta gastarlo. Por fino que sea el objeto y rápida que vaya, no lo atraviesa, y cuesta lo mismo con cien triángulos que con un millón.
- El remolino usa senos y cosenos: se calculan de ocho en ocho con un polinomio, y los del giro el doble de fino salen de los otros con la fórmula del ángulo doble.
- **A cambio** no chocan entre sí, y con objetos de detalle más fino que 1/50 de su tamaño chocan de forma aproximada.

### Clones

Cualquier objeto puede repetirse: en reja, en corona, en espiral o repartido sobre otro.

- **El documento solo guarda cómo se reparten**, y las copias comparten la malla: 20 000 ocupan casi lo mismo que una.
- **Cada copia se calcula sin saber de las demás**, y cualquier fotograma sin los anteriores. A su sitio se le suman, por este orden, el paso (de la primera a la última), el azar, la onda, la aparición y el campo.
- **El campo es otro objeto**: las copias cercanas se apartan, cambian de tamaño, giran o toman otro color. Si se anima, el efecto lo sigue.
- Sobre otro objeto, a cada copia le toca un trozo igual de superficie, así que no se amontonan en las zonas de triángulos pequeños.
- **Convertir en objetos** las deja sueltas, para retocar una.
- En el archivo es un bloque `CLON` que las versiones anteriores se saltan.
- **A cambio**, sin física todas se mueven a la vez con las claves del original.
- **Con física**, cada copia es un cuerpo más de la simulación, y solo se guarda dónde está en cada fotograma. Las copias se hacen después, con la malla y los colores de siempre.

### Curvas

- **El documento guarda los puntos y los ajustes**, y la malla se rehace al cambiarlos. Van en los bloques `LINE` y `NUDO`.
- La línea pasa por todos los puntos. La separación entre ellos cuenta al calcularla, así que dos puntos muy juntos no hacen un lazo.
- El tubo y la cinta llevan su orientación de un tramo al siguiente girando lo mínimo. Si se calculara en cada punto por separado, se retorcerían donde la curva cambia de lado.
- **Se editan en modo objeto**, sin un modo propio: al elegir una curva ya se ven sus puntos.
- **Recorrer una curva escribe claves normales**, que se retocan como las demás. A cambio, si la curva cambia hay que repetirlo. Los clones sí la siguen siempre.
- Al modelarla a mano pasa a ser una malla normal, como los textos.

### Romper objetos

- Cada pedazo es la parte del objeto que está más cerca de su semilla que de las demás, o un ladrillo. Se corta con las mismas operaciones de sólidos del resto del programa, así que salen cuerpos cerrados que encajan.
- El tamaño del objeto se aplica antes de cortar. Si no, en un muro hecho con un cubo estirado los ladrillos salían como tablones.
- **Aguanta** es una clase más de la física: un cuerpo quieto que se suelta al recibir un golpe.

### Textos

- **El texto es el nombre del objeto.** Al cambiarlo se rehace la malla.
- Los contornos de la letra se rellenan respetando sus huecos, y salen mallas cerradas, con las que se puede cortar o unir.
- La malla va en el archivo, así que el proyecto se ve igual en un equipo sin esa letra. Los ajustes son un bloque `TEXT`.
- Al modelarlo a mano deja de ser un texto y pasa a ser una malla normal.

### Vídeo

- **GIF**: cada fotograma lleva su propia paleta, repartida según los colores que tiene, y solo los píxeles que han cambiado. La trama que disimula los saltos de color no se mueve, para que la imagen no tiemble.
- **AVI**: cada fotograma es un JPEG. Se puede cortar por cualquier fotograma. Ocupa más que los formatos modernos, que comparan unos fotogramas con otros.
- **MP4**: H.264 con sonido AAC, escritos por el propio programa. De cada fotograma se guarda solo lo que cambia. La imagen de la que sale la siguiente la da el mismo lector que abre los vídeos: lo escrito es siempre lo que se verá.
- Se escribe en un archivo aparte que toma su nombre al terminar: si se cancela, no se pierde el que hubiera.

### Sonido

- Se leen WAV, MP3, FLAC, AAC (en `.m4a` y en los vídeos), Opus y Vorbis (en `.ogg`, `.opus` y en los vídeos). El MP3 coincide con los archivos de prueba de la norma, y se le quita el silencio que añade el formato al principio y al final, para que no se retrase. El FLAC sale exacto. Opus lee enteros los doce archivos de prueba de la norma, y al menos el 99,97 % de las muestras son idénticas; el resto difiere en el redondeo. De más de dos canales se hace una mezcla en estéreo.
- Cada sonido se guarda ya descomprimido, en 16 bits, dentro del proyecto (bloque `SONI`). Recortarlo no lo cambia: se guarda qué parte suena y cómo se funde (bloque `SONC`). Se mezclan todos al empezar a reproducir o a exportar, a 44 100 muestras por segundo.
- En el MP4 el sonido va comprimido. En el AVI, detrás de cada fotograma va su trozo de sonido, así no se desacompasan. Con imágenes sueltas se guarda un WAV en la misma carpeta.

### Montaje

- Todo se pone encima de la imagen ya acabada, en orden, y va en un bloque `CLIP` con sus archivos. Recortar no los cambia: se guarda qué parte se ve.
- En la vista se pone sobre una copia, así que mover un título no obliga a calcular la escena de nuevo. Al exportar, si algo la tapa entera, ni se calcula.
- Las claves de cada cosa van en un bloque `CLAV`, y se mueven con ella. Las pendientes puestas a mano de cualquier curva van en `PEND`.
- Al partir algo que crece o se funde, las dos mitades se ven igual que antes: cada una se queda con su trozo del cambio.
- Se leen vídeos Motion JPEG, en los que cada fotograma vale por sí mismo, y H.264, H.265, VP9 y AV1, de 8 y de 10 bits, en `.mp4`, `.mov`, `.m4v`, `.webm` y `.mkv`. El entrelazado se lee en H.264. No se leen VP8, H.265 entrelazado, 12 bits ni color distinto de 4:2:0, y se avisa.
- En H.264, H.265, VP9 y AV1 cada fotograma depende de otros. Para saltar a uno se empieza en el fotograma completo anterior, y se guardan unos 40 MB de los ya vistos para poder ir hacia atrás.
- El lector de H.264 se ha comparado con otro en una veintena de vídeos de tres codificadores, con ajustes distintos: ningún punto de ningún fotograma sale diferente. Con más de 23 000 archivos dañados, nunca se ha cerrado. De los 195 vídeos oficiales de prueba de la norma, 176 salen exactos, con todos los entrelazados que le tocan (72); los otros 19 usan clases de color o modos poco corrientes, y se rechazan con un aviso.
- El de H.265 acierta 146 de los 147 vídeos oficiales de prueba de la norma que le tocan. El otro lleva la luz y el color con distintos bits, y se rechaza con un aviso. Con más de 9000 vídeos dañados, tampoco se ha cerrado.
- El de VP9 se ha pasado por 225 vídeos oficiales de prueba: 215 salen exactos y los otros 10 llevan una clase de color que se rechaza con un aviso. Con unos 2100 vídeos dañados, nunca se ha cerrado.
- El de AV1 saca exactos 104 vídeos de prueba, oficiales y propios. Se rechazan con un aviso los que llevan varios tamaños de imagen dentro. Con más de 8000 vídeos dañados, nunca se ha cerrado.
- Lo que en un vídeo HDR brilla más que la pantalla se aprieta poco a poco; lo corriente no cambia.
- Se abre solo el fotograma que hace falta, y se conserva mientras se vea.

### Cámara y acabado

- El desenfoque sale de trazar los rayos desde distintos puntos de la lente, no de emborronar la imagen, así que también es correcto en los reflejos.
- El acabado se aplica al enseñar la imagen: cambiarlo no obliga a calcularla de nuevo.
- Están en el bloque `LENT`. Las claves de materiales, luz y lente van en bloques `TINT`.

### Física

Sigue la dinámica basada en posiciones (XPBD) con 480 pasos por segundo. En cada paso todo avanza por su cuenta, se corrigen las posiciones para que los hilos no se estiren y los cuerpos no se atraviesen, y la velocidad sale de lo que se ha movido cada cosa.

- Los hilos de una tela se recorren de ida y vuelta en cada paso. Con un solo sentido la corrección no es simétrica y la tela ganaba energía de la nada: se agitaba incluso en caída libre.
- El mismo comienzo da siempre el mismo resultado, bit a bit, con uno o con muchos hilos. Lo que se corrige se reparte en grupos en los que nada mueve lo mismo que otra cosa, y esos grupos salen de los datos, no de los hilos que haya.
- Los choques entre cuerpos se reparten por niveles que respetan el orden, y dan lo mismo que haciéndolos de uno en uno. Con los grupos que usan las telas, más cortos, una torre de cajas se caía: el peso tardaba demasiado en llegar abajo.
- El rozamiento que sobra en un apoyo se gasta en frenar lo que resbala a menos de 15 cm/s. Sin eso, en una pila de muchos cuerpos quedaba un deslizamiento lento que acababa por tirarla. Aplicarlo también a lo rápido estropeaba las rampas y los rebotes.
- **Líquidos**: gotas que se apartan o se juntan hasta tener la densidad que toca (*position based fluids*), dentro de los mismos pasos que lo demás. Lo que flota nota el empuje del líquido que aparta. La superficie se saca de las gotas en cada fotograma, solo donde las hay.
- Al caer de golpe, las gotas ganaban energía de la nada y salían despedidas a 5 m. Ahora ninguna puede ir mucho más deprisa que la más rápida de sus vecinas, y ese margen se cuenta en energía: contado en velocidad, a las que ya iban rápido les seguía regalando mucha.
- Una gota suelta o un hilo fino apenas ocupan una celda de la reja, y la piel perdía hasta tres cuartas partes de su volumen. Donde hay pocas gotas, cada punto se lleva ahora a su distancia exacta. Y con gotas muy desperdigadas solo se guardan los bloques que se usan: una que salga lejos ya no deja más basta la piel de las demás.
- **Líquidos y telas**: para las gotas, una tela es una pared que se mueve, con el grosor de una gota. Cada gota recuerda en qué lado estaba, y si la tela se mueve de otra forma que la esperada vuelve a él. Lo que empuja cada gota se reparte entre los triángulos que ocupa: sin eso, una tela que caía al agua salía disparada a 14 m/s.
- La tela mojada carga con el peso del agua que la toca hasta el paso siguiente. Antes saltaba como un muelle y lanzaba fuera una de cada cinco gotas. El peso que se le suma tiene un tope de cien veces el suyo: con más se estiraba como una goma.
- **Qué puede chocar con qué** se decide ordenando los cuerpos a lo largo de un eje, y los puntos de cada pareja se miran de ocho en ocho.
- Las copias iguales, aunque estén movidas o giradas, comparten la forma con la que chocan. Una reja de distancias descarta enseguida los puntos que no pueden tocarla.
- Los choques se resuelven en varios hilos sin esperar a que acabe cada grupo: uno empieza en cuanto terminan aquellos de los que depende. El resultado es el mismo que de uno en uno.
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
| Path tracing a 720p, escena de ejemplo | Sin fijar | 49 M muestras/s | 30 M muestras/s, con vidrio, texturas, muestreo de lámparas y atmósfera |
| Ruido a igual tiempo con una lámpara pequeña (varianza) | Sin fijar | 1 | Unas 50 veces menor |
| Ruido a igual tiempo en la escena de ejemplo (varianza) | Sin fijar | 1 | Un 20 % menor |
| Ruido a 64 muestras, por el reparto de las muestras (varianza) | Sin fijar | 1 | Entre un 20 y un 45 % menor, con un 5 % más de tiempo |
| Error tras quitar el ruido, escena de ejemplo a 16 / 64 / 256 muestras (niveles de 255) | Sin fijar | 2,9 / 2,4 / 2,3 | 1,9 / 1,3 / 0,9 |
| Andar sobre una malla de 1 M de triángulos, por paso | Sin fijar | 6,8 ms | 0,25 ms |
| Path tracing a 720p, 1 M de triángulos | Sin fijar | 17 a 20 M muestras/s | 26 a 34 M muestras/s |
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
| Mover una malla de 245 000 caras en modo edición, por fotograma | Sin fijar | 33 a 35 ms | 15 a 16 ms |
| Mover una malla de 980 000 caras en modo edición, por fotograma | Sin fijar | 105 a 113 ms | 36 a 39 ms |
| Insertar caras en todas las de la malla de 245 000, por fotograma | Sin fijar | 101 a 133 ms | 57 a 60 ms |
| Unir dos cuerpos de 20 000 caras | Sin fijar | 60 ms | 15 ms |
| Unir dos cuerpos de 245 000 caras | Sin fijar | 3,3 s | 0,16 s |
| Reducir 1 M de triángulos a la mitad, al 10 % y al 1 % | Sin fijar | 0,55 a 2,3 s con un hilo | 0,2 a 0,4 s |
| Rehacer una esfera abierta de casi 1 M de triángulos con 128 y 256 cuadrados | Sin fijar | No se podía | 0,6 y 2,1 s |
| Rehacer 1 M de triángulos con 256 cuadrados a lo largo | Sin fijar | No existía | 0,2 s |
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
| Posar 20 huesos, 90 000 triángulos, por fotograma | < 33 ms | 6 ms | 5 ms |
| Posar 20 huesos, 1 M de triángulos, por fotograma | < 33 ms | 23 ms | 14 ms |
| Repartir 1 M de triángulos entre 20 huesos, al crearlos | Sin fijar | 442 ms | 57 ms |
| Pintar pesos en 1 M de triángulos, por fotograma | < 33 ms | 94 ms | 33 a 37 ms |
| 200 pinceladas de pesos en 1 M de triángulos, en el historial | Sin fijar | 516 MB, y perdía los pasos más antiguos | 170 MB con todos |
| Simular una tela de 10 000 vértices, por fotograma | Sin fijar | 72 a 83 ms | 12 a 14 ms; 49 ms con un hilo |
| Simular 200 cajas que caen y se amontonan, por fotograma | Sin fijar | 59 a 81 ms | 12 a 19 ms; 44 a 66 ms con un hilo |
| 576 cubos redondeados que caen como clones, por fotograma | Sin fijar | 98 ms | 41 ms |
| Lo mismo con 1056 | Sin fijar | 235 ms | 91 ms |
| Lo mismo con 1056 sin redondear, un hilo | Sin fijar | 585 ms | 225 ms |
| 1000 aros que caen y se amontonan, por fotograma | Sin fijar | 74 ms | 48 ms |
| Hacer crecer 8000 pelos, 264 000 triángulos | Sin fijar | No existía | 4 ms |
| Hacer crecer 100 000 pelos, 3,3 M de triángulos | Sin fijar | No existía | 39 ms |
| Un toque del peine y rehacer 8000 pelos | < 33 ms | No existía | 5 ms; 48 ms con 100 000 |
| Un fotograma con 5000 partículas a la vista | < 33 ms | No existía | 5 ms, también con remolino |
| Un fotograma con 20 000 partículas de 5 s, 1,6 M de triángulos | Sin fijar | 17 ms; 45 a 47 con remolino | 17 ms, también con remolino |
| Lo mismo chocando con 5 obstáculos de 25 600 triángulos | Sin fijar | 55 ms; 333 si se mueven | 35 ms; 42 si se mueven |
| Preparar esos 5 obstáculos, una sola vez | Sin fijar | 520 ms | 330 ms |
| Mover con inercia y viento 8000 pelos, por fotograma | < 33 ms | No existía | 4 ms; 39 con 100 000 |
| 200 pasos de historial con 1000 objetos | Sin fijar | 23 MB | 1 MB |
| RAM con la escena de ejemplo | < 100 MB | 26 a 28 MB | 41 MB; 110 MB con el render en vivo |
| RAM con 1 M de triángulos | Sin fijar | Sin medir | 94 MB; 227 MB con el render en vivo |
| RAM con 4 M de triángulos | Sin fijar | Sin medir | 215 MB; 547 MB con el render en vivo |
| Inicio, hasta ver la ventana | < 500 ms | 29 a 42 ms, el primer visor | 120 a 145 ms; 400 ms la primera vez |
| CPU en reposo | 0 % | 0 ms en 1 s | 0 ms en 1 s |
| Tamaño del ejecutable | < 10 MB | 0,5 MB | 8,6 MB |

Cómo leer estos datos:

- Las 200 cajas no se han vuelto a medir desde que los choques van más rápido (revisión 32): la cifra de la tabla es la anterior.
- En la revisión 30 se han vuelto a medir el dibujo, el path tracing, las 200 cajas y el tamaño. Los tres primeros siguen igual o algo mejor, así que se deja la cifra anterior.
- Las filas de escultura, esqueletos, path tracing, cielo, edición, sólidos, archivos y tamaño se han medido en la fecha indicada con la revisión 20. Las demás vienen de la revisión anterior.
- Las filas de mover e insertar caras y las de los 20 huesos se han vuelto a medir en la revisión 27; su «antes» es la 26.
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
- Con 245 000 caras seleccionadas, mover o extruir tarda unos 16 ms por fotograma, e insertar, que deja 1,2 millones de caras, unos 60. Con 980 000, que es casi el tope de un millón, mover roza la fluidez, con unos 38 ms, e insertar tarda unos 180. Con una imagen puesta insertar tarda más, porque hay que repartirla de nuevo en cada fotograma.
- Con el sol ya puesto, el color del cielo se aparta del patrón un 1,6 % de media y hasta un 6,6 %.
- Los huesos deforman con mezcla lineal: los giros muy grandes estrechan la articulación. El reparto automático puede dejar pequeñas abolladuras en axilas e ingles, que se corrigen pintando.
- El pelo pide mucho al render: una escena con 42 000 pelos (3,4 M de triángulos) baja a 12 M de muestras/s y tarda 0,4 s en prepararse.
- Pintar pesos con un millón de triángulos se queda en el límite de la meta de 33 ms por fotograma.
- La física va entre 3,5 y 4 veces más rápido con 12 hilos que con uno, y casi no gana de 6 a 12. A 24 fotogramas por segundo alcanza el tiempo real con telas de 10 000 vértices o 200 cuerpos, no con escenas mucho mayores.
- Con 4096 cubos amontonados, cada fotograma de física tarda unos 75 ms de media y 110 en el peor momento. Con 4000 bolas, unos 0,04 s.
- Un fotograma de vídeo H.264 a 1080p está listo en unos 25 ms al reproducir, 40 al saltar y 90 de media hacia atrás. Descifrar uno de H.265 lleva unos 9 ms a 1080p y unos 30 a 4K con 10 bits; uno de VP9, 8 y 15; uno de AV1, unos 14 a 1080p. El 4K a 24 fotogramas por segundo cabe, y el fotograma siguiente se prepara por adelantado, pero con una escena pesada aún se puede perder alguno. La silueta de un objeto a 1080p cuesta 28 ms, y 50 al exportar.
- Una lona de 1600 cuadros con unas 12 000 gotas encima tarda unos 58 ms por fotograma.
- La reducción de ruido solo va entre 4 y 5 veces más rápido con 12 hilos que con uno. Lo más probable es que la limite el ancho de banda de memoria.

## 8. Calidad

- `edilpir-stress` prueba escenas enormes, uso aleatorio y archivos dañados. Cada fallo que encuentra se corrige y, si es posible, queda cubierto por una prueba automática.
- El revisor y el lector principal se comparan con archivos a los que se cambian datos y se les rehace el CRC, para que solo se note leyendo lo que dicen. En más de 60 000 archivos coincidieron siempre en cuáles valen.
- El cielo se compara con un patrón escrito aparte, en doble precisión y con muchos más pasos, para ocho alturas del sol y brumas. Los metales rugosos y el vidrio esmerilado se comprueban con una esfera dentro de un horno: tiene que devolver toda la luz que recibe. La tabla del vidrio se comparó, entre sus puntos, con la cuenta exacta: se aparta un 0,2 a un 0,6 % de media y, con índices casi iguales a 1 y mirando al ras, hasta un 9 %.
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
- [x] Ventana en Linux, a falta de probarla en un equipo con Linux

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
- [x] Matemáticas y geometría en el núcleo
- [x] Rasterizador en el núcleo
- [x] Esqueletos: huesos, posturas, claves y exportación a glTF
- [x] Formato `.edil` e imágenes en el núcleo
- [x] Escena e historial en el núcleo
- [x] Retocar a mano el reparto de la malla entre huesos
- [x] Importar esqueletos de glTF
- [x] Física: telas, cuerpos rígidos, obstáculos animados y viento
- [x] Cámara, herramientas y selección del editor en el núcleo
- [x] Física en varios hilos
- [x] Reparto entre hilos y panel de animación en el núcleo
- [x] BVH y todos los paneles en el núcleo
- [x] Menús, buscador, iconos, asas en la vista, bola de ejes y panel con secciones, ojos y nombres
- [x] Vista ortográfica
- [x] Cuatro vistas a la vez
- [x] Sólidos, cielo y OBJ en el núcleo
- [x] Organización del render en el núcleo
- [x] Pinceladas, pesos y huesos en el núcleo
- [x] Nodos de los materiales
- [x] Pelo, con pincel para peinarlo, inercia y viento
- [x] Partículas, que chocan con los objetos
- [x] Clones con efectos: paso, azar, onda, aparición y campo
- [x] Textos con volumen
- [x] Exportar vídeo en AVI y GIF
- [x] El panel, aplicado a todos los elegidos
- [ ] Resto del editor y ventana en el núcleo
- [x] Animar los materiales, la luz y la lente
- [x] Curvas, y objetos, cámara y clones que las recorren
- [x] Romper objetos en pedazos
- [x] Desenfoque y acabado de la imagen
- [x] Editar las curvas de las claves de materiales y luz
- [x] Líquidos
- [x] Sonido, también en el vídeo
- [x] Clones que caen y chocan
- [x] Montaje de vídeo: imágenes, vídeos, títulos, fundidos y mezclas
- [x] Agua que empuja a las telas
- [x] Animar el montaje con claves
- [x] Sonidos en MP3 y FLAC
- [x] Composición por nodos
- [x] Animar la composición, usar otras imágenes y separar objetos
- [x] Abrir vídeos en `.mp4`
- [x] Exportar en `.mp4`
- [x] Abrir vídeos H.265
- [x] Abrir vídeos VP9, `.webm` y `.mkv`, y H.264 de 10 bits
- [x] Sonido Opus y Vorbis
- [x] Abrir AV1 y H.264 entrelazado
- [x] Vista de materiales, biblioteca, temas y preferencias

### Después

El orden se decidirá según el uso real: el modo de juego y los scripts, macOS y ARM64 optimizado, y extensiones.

### Modo de juego y scripts

Plan hablado en diciembre de 2026. Ya está hecho entero: **Jugar**, exportar el juego, los scripts en los cuatro lenguajes y los nodos.

**La idea.** Un solo programa ligero que toma lo mejor de tres:

- De **Blender**, las herramientas para crear: modelar, esculpir, animar y renderizar.
- De **Cinema 4D**, lo fácil: clonar, añadir un efecto, mover un control y tener ya algo que se mueve bien.
- De **Unity**, que lo creado responda: se pulsa una tecla y el personaje salta.

No se trata de copiarlos enteros. La ventaja está en no tener que exportar de un programa a otro: se modela, se pulsa **Jugar** y se prueba en el mismo sitio.

**Cómo se integra.** Será un espacio de trabajo más, «Juego», junto a los de modelar o animar. No es una casilla de configuración ni un plugin que haya que instalar.

**Para qué servirá.** Juegos pequeños o de estilo sencillo, recorridos interactivos y demostraciones de productos. Edilpir dibuja con el procesador, así que un juego grande y realista no iría fluido.

**Dos maneras de dar comportamiento:**

- **Con nodos**, para quien no programa: «al tocarlo → da un punto y desaparece».
- **Con scripts**, en C, Zig, ensamblador o Fortran, a elegir en cada script. Un mismo proyecto puede mezclarlos.

| Lenguaje | Para qué va mejor | Qué instala quien programa |
|---|---|---|
| C | Lo más conocido, con muchos ejemplos | El compilador de Zig, que también compila C y ensamblador |
| Zig | El que más errores detecta de los cuatro | El mismo |
| Ensamblador | Funciones cortas y muy rápidas; depende del procesador | El mismo |
| Fortran | Cálculos con muchos números | El de Zig y, además, gfortran de 64 bits |

El compilador no va dentro de Edilpir: solo lo instala quien escriba scripts. Quien reciba un juego exportado no instala nada.

**Cómo se usa un script:**

1. Se selecciona un objeto y, en la página **Juego**, se elige el lenguaje y un ejemplo que ya funciona.
2. El código se abre debajo de la escena (F4) y se guarda dentro del proyecto.
3. Al dejar de escribir, Edilpir lo comprueba. Si hay un error, enseña la línea.
4. Se pulsa **Jugar**.

Los lenguajes tienen las mismas órdenes (mover, saltar, sonar, crear, borrar, detectar choques), definidas una sola vez. Un ejemplo en C:

```c
#include "edilpir.h"

void al_actualizar(Objeto yo, float segundos) {
    if (tecla(DERECHA)) mover(yo, 3 * segundos, 0, 0);
    if (tecla_pulsada('E') && en_suelo()) saltar(2);
}
```

**Para que un fallo no haga daño:**

- Los scripts corren en un **proceso aparte**. Si uno falla o se queda colgado, se detiene ese proceso y la escena sigue abierta.
- **Modo seguro**, activado de serie: comprueba lo que cada lenguaje permita. Zig y Fortran detectan muchos errores al ejecutar; C, algunos; el ensamblador, casi ninguno.
- **Modo rápido**, para exportar lo que ya funciona.
- **Los scripts de otros** no corren hasta que se da permiso, y el permiso es para ese texto exacto: si cambia, se vuelve a preguntar.

**Cómo funcionan los scripts:**

- Todos los de una escena se compilan juntos en un programa pequeño, que se guarda para no repetirlo mientras no cambien.
- En cada imagen, Edilpir le manda por una tubería dónde está cada objeto y qué teclas hay pulsadas, y él contesta con lo que quiere cambiar. No comparten memoria: un puntero perdido solo estropea al script.
- Si no contesta en un tiempo razonable, se cierra y se dice en qué script estaba.
- El texto se guarda en un bloque `GUIO` del archivo, que las versiones anteriores se saltan. El juego exportado lleva el programa ya compilado.

- **Mover es dar velocidad.** Si un script o un nodo mueve un objeto con física, se le da la velocidad de ese movimiento, y así empuja lo que encuentra. Por encima de 30 m/s se toma por un salto a otro sitio.
- Las copias entran en la física al crearse y dejan su hueco al borrarse, así que un juego puede disparar sin parar sin que la simulación crezca.

**Cómo funcionan los nodos:**

- Se guardan en orden, como los de los materiales, y se recorren una vez por imagen y por objeto.
- Una salida es una señal (pasa o no pasa) o un número, y cualquiera se conecta con cualquiera.
- Lo que ocurre de golpe, como dar puntos, solo se hace al encenderse la señal. Lo demás, mientras dure.
- Solo copia el original: una copia que se copiara a sí misma no acabaría nunca.
- No pasan por ningún compilador. Si los scripts de una escena fallan, los nodos siguen.
- En el archivo son un bloque `HACE` que las versiones anteriores se saltan.

**Cómo funciona lo que ya hay:**

- Se juega con una copia de la escena, que se tira al salir. El documento no se entera.
- Quien camina es una cápsula que choca con los triángulos de los objetos. Sube escalones de hasta un 22 % de su altura, y en una cuesta suave no resbala.
- **Andar no necesita claves.** De cada pieza o hueso se mira dónde está, su forma y si tiene pareja al otro lado; con eso se sabe cuáles son piernas y brazos. El paso avanza con los metros recorridos, no con el tiempo, y por eso los pies no patinan.
- **La tela sostiene por arriba, pero no hace de pared.** Quien la pisa empuja sus puntos hacia abajo, y la tela lo levanta a él.
- **En el agua** se mide qué parte del cuerpo está dentro, contando las gotas de alrededor. De ahí salen el empuje, el freno y la corriente que lo arrastra.
- La física calcula a su ritmo de siempre. Si el ordenador no da abasto, el tiempo pasa más despacio en vez de acumular retraso.
- La imagen se dibuja más pequeña y se estira cuando hace falta. En un i5-10400, la escena de ejemplo del juego va a entre 50 y 65 imágenes por segundo a 1440 × 900 y a 1920 × 1080.
- Mientras la imagen se mueve no hay varias que promediar, así que los bordes se suavizan en una sola pasada. Quedan sin dientes y algo más blandos.
- Los papeles son un bloque `PAPL` del archivo, que las versiones anteriores se saltan.
- El juego exportado es una copia del propio programa con la escena pegada al final. Al abrirse mira si lleva una y, si la lleva, juega en vez de editar. Como contiene el programa entero, se reparte con su misma licencia, la GPL.

**Orden:**

- [x] **Jugar** básico: teclado y ratón con la física en marcha (revisión 39)
- [x] Papeles sin programar: gira, va y viene, se recoge, trampolín, peligro, meta y se atraviesa (revisión 39)
- [x] Scripts en C, Zig y ensamblador, con proceso aparte y modo seguro (revisión 40)
- [x] El personaje anda, pisa telas y nada (revisión 40)
- [x] Scripts en Fortran (revisión 41)
- [x] Comportamientos con nodos (revisión 41)
- [x] Los scripts dan velocidad, y sus copias entran en la física (revisión 41)
- [x] Exportar el juego como un programa que se abre solo

**Idea para más adelante:** Ada/SPARK como lenguaje opcional, con un botón «Demostrar». Permite probar, antes de ejecutar, que no habrá errores como dividir por cero. Solo comprueba lo escrito en SPARK, así que no sirve para revisar scripts de otros lenguajes.

El **CAD** se tratará casi como otro producto. Necesita un núcleo de sólidos exactos (B-rep) y un solucionador de restricciones, muy distintos de las mallas.

## 10. Fuera de alcance por ahora

CAD y aceleración por GPU. Son parte de la visión, pero no se empieza ninguno hasta que modelar y renderizar funcione bien.

## 11. Riesgos

| Riesgo | Respuesta |
|---|---|
| Alcance inabarcable | Versiones pequeñas y completas; lista explícita de exclusiones |
| Errores de memoria al ampliar el núcleo | Un módulo cada vez, con las mismas pruebas; estrés y archivos dañados en cada paso |
| Límites de la CPU frente a la GPU en escenas grandes | Medir pronto; nivel de detalle; GPU opcional |
| Reinventar demasiado | Construir lo que diferencia; justificar el resto |

## 12. Cambios respecto a la primera versión

| Antes | Ahora | Motivo |
|---|---|---|
| Competir con cuatro programas a la vez | Una identidad inicial concreta | Permite acabar algo y demostrarlo |
| Cada cálculo donde se usa | Un núcleo común, por módulos (desde la revisión 8) | Una sola versión de cada cosa, medida y probada |
| Sin dependencia de GPU | Lo mismo, admitiendo GPU opcional futura | Coherente con aprovechar el hardware |
| Interfaz en la fase 4 | Ventana y visor desde el primer día | No se puede probar el modelado a ciegas |
| Fases por subsistema | Versiones completas de principio a fin | Cada etapa se puede usar |
| Sin mención a deshacer, dependencias, licencia ni automatización | Decisiones tempranas explícitas | Son caras de añadir después |
| CAD junto al resto | Aplazado y separado | Requiere otro núcleo geométrico |
| Árbol de directorios completo | Módulos según se necesitan | Evita carpetas vacías |
