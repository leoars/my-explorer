# My Explorer

[English](README.md) · [Português (Brasil)](README.pt-BR.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Italiano](README.it.md)

**Suite My:** **My Explorer** · [My Notepad](https://github.com/leoars/My-Notepad/blob/main/docs/readme/es.md) · [My Paint](https://github.com/leoars/my-paint/blob/main/docs/readme/es.md) · [My Calc](https://github.com/leoars/my-calc/blob/main/docs/readme/es.md)

My Explorer es un gestor de archivos nativo para macOS. Reúne árbol de carpetas, pestañas, barra de comandos y varias vistas con la Papelera, los volúmenes, iCloud y las aplicaciones del Mac.

![Carpeta de fotos en Iconos grandes, con miniaturas, una foto seleccionada y el panel de vista previa abierto](docs/screenshots/navigation-es.png)

## Instalar

Abre el DMG, copia **My Explorer** en **Aplicaciones**, expulsa la imagen de disco y abre la aplicación. Las versiones publicadas están firmadas con Developer ID y notarizadas por Apple. [Descargar para Mac](https://github.com/leoars/my-explorer/releases/latest)

Requiere macOS 14 o posterior, en Apple Silicon o Intel. Si actualizas desde una versión anterior, macOS puede volver a pedir los permisos de privacidad y el acceso a las contraseñas que la aplicación guardó en Llaveros.

Para instalar My Explorer, My Notepad, My Paint y My Calc de una vez, usa el [instalador de la suite My](https://github.com/leoars/my-suite/blob/main/docs/readme/es.md).

## Funciones

### Navegación

- Árbol de carpetas con Carpeta personal, Escritorio, Documentos, Descargas, Imágenes, Música, Vídeos, Este Mac, Volúmenes, Almacenamiento en la nube, Búsquedas guardadas, iPhone y iPad y Papelera.
- **iCloud Drive** y la carpeta local de **Dropbox** tienen filas propias en el árbol cuando existen en este Mac. Son las carpetas que macOS y la app de Dropbox mantienen en el Mac; My Explorer no se conecta a ninguno de los dos servicios.
- **Favoritas** y **Recientes** ocupan una fila cada una en el árbol y abren sus carpetas en la lista. La lista se puede ordenar por columna o dejar en el orden del grupo, y las favoritas se ordenan arrastrándolas en la lista. Las carpetas de la nube también pueden ser favoritas.
- Sección **Etiquetas** en el árbol, con los colores del sistema y las etiquetas ya vistas: un clic busca en el Mac los elementos con esa etiqueta.
- Pestañas, cada una con su propio historial, selección, orden y filtro. El botón de nueva pestaña queda justo después de la última.
- Varias ventanas: **Archivo › Nueva ventana** (⌘N) o el menú del icono en el Dock abre otra ventana en la carpeta de la ventana del frente, con sus propias pestañas.
- Una sola barra de direcciones: muestra la ruta de carpetas en la que puedes hacer clic y se convierte en la ruta en texto cuando haces clic en ella, con sugerencias mientras escribes. La ruta de un archivo, como `~/Documents/notas.txt`, abre su carpeta con el archivo seleccionado.
- **Atrás**, **Adelante**, **Subir** y **Actualizar**. La lista se actualiza sola cuando los archivos cambian desde fuera.
- **Filtrar esta carpeta** por nombre y **Buscar archivos…** por nombre, extensión, contenido, fecha y etiquetas, en esta carpeta o en todo el Mac. Las búsquedas se pueden guardar en el árbol.
- Menús dentro de la ventana (My Explorer, Archivo, Editar, Ver, Navegar, Ventana, Ayuda), además de la barra de menús de macOS.
- Las carpetas y los archivos arrastrados al icono en el Dock se abren en una pestaña. En Opciones › General, el “Mostrar en Finder” de otras apps puede abrirse en My Explorer.

### Vistas y ordenación

- Cinco modos, recordados por carpeta: **Detalles**, **Lista**, **Iconos pequeños**, **Iconos grandes** y **Galería**.
- En Iconos grandes y en Galería, las fotos y los vídeos aparecen con miniatura.
- **Ordenar** por nombre, fecha de modificación, tipo o tamaño, en orden ascendente o descendente.
- En Detalles, arrastra las cabeceras para cambiar el orden o el ancho de las columnas.
- **Agrupar por** nombre, tipo, fecha de modificación, tamaño o etiqueta, en Detalles y en las vistas de iconos, con grupos de fechas (Hoy, Ayer, Antes en esta semana…). Los grupos se contraen con un clic, y la elección se guarda por carpeta.
- Los colores de las etiquetas del Finder aparecen junto al nombre en la lista y debajo de los iconos.
- **Vista rápida** con la barra espaciadora, como en el Finder.
- **Elementos ocultos** y **Extensiones de nombre de archivo** en el menú Ver.

![Carpeta de documentos en Detalles, con las columnas Nombre, Fecha de modificación, Tipo y Tamaño](docs/screenshots/details-es.png)

### Operaciones con archivos

- Barra de comandos con **Nuevo**, **Cortar**, **Copiar**, **Pegar**, **Cambiar nombre**, **Compartir** y **Eliminar**.
- **Nuevo** › Carpeta, Archivo de texto, Imagen PNG, Imagen JPEG o Archivo Markdown crea el elemento directamente en la lista, con el nombre listo para editar: Intro mantiene el nombre y Esc cancela el elemento. En una nube o en un servidor, **Nuevo** › solo tiene Carpeta.
- El mismo **Nuevo** › está en el menú de un espacio vacío de la lista y, en el árbol, en el menú de una carpeta, un volumen o una conexión de nube, donde crea el elemento dentro de la carpeta en la que se hizo clic. La lista siempre deja un espacio vacío después del último elemento, para que una carpeta llena todavía tenga dónde hacer clic.
- Los elementos cortados se ven atenuados hasta que se pegan.
- Copiar y mover con progreso, pausa y verificación. Si el nombre ya existe: reemplazar, combinar carpetas, conservar ambos u omitir.
- Las copias, los traslados y las eliminaciones se ejecutan a la vez: una fila para cada uno en la ventana de progreso, con su propio **Pausar** y **Cancelar**. Una operación sobre elementos que otra está usando espera su turno y empieza sola.
- **Deshacer** para hasta 20 copias, traslados y eliminaciones de la sesión.
- Cambiar el nombre en el propio lugar con F2 o con un segundo clic lento sobre el nombre. Con varios elementos seleccionados, cambiar el nombre de todos a la vez, como en el Finder: reemplazar texto, añadir texto o numerarlos, con vista previa.
- **Duplicar** y **Crear acceso directo**, que crea un alias del Finder junto al elemento.
- Al arrastrar, detenerse sobre una carpeta la abre, y detenerse sobre otra pestaña pasa a ella.
- Papelera en el árbol, donde puedes soltar archivos de la lista, con **Restaurar**, **Eliminar definitivamente…** y **Vaciar papelera…**.
- Después de eliminar, queda seleccionado el elemento siguiente: basta con volver a pulsar Del para eliminarlo también. Se puede desactivar en Opciones.
- Cuando falta permiso para mover una carpeta a la Papelera, macOS pide la contraseña de administrador, como en el Finder. Cuando quien lo impide es la privacidad de macOS (por ejemplo, en iCloud Drive sin acceso total al disco), la app lo explica y abre el ajuste.
- **Comprimir en ZIP** y **Extraer ZIP**. El ZIP toma el nombre del archivo sin la extensión, y los archivos con el mismo nombre van al mismo ZIP.
- Un ZIP de este Mac se abre como carpeta, en el árbol y en la lista: copia, pega, mueve, cambia nombres, crea carpetas y elimina dentro de él, con **Deshacer**. Cuando modificas un archivo abierto desde un ZIP, la app ofrece actualizar el ZIP.
- Arrastrar y soltar dentro de la aplicación, hacia otras aplicaciones y desde ellas.
- **Propiedades** con ruta y permisos; en un volumen, capacidad total, usada y libre. Propiedades se abre en una ventana propia, que se puede mover.
- **Propiedades** de varios elementos: cuántos son, su tipo y el tamaño total, contando lo que hay dentro de las carpetas.
- **Bloqueado** y **Comentarios** en Propiedades, como en el Finder. Un elemento bloqueado pide confirmación antes de ir a la Papelera.
- **Abrir con**, con las apps que abren los archivos seleccionados, **Otra…** y el cambio de la app predeterminada para el tipo de archivo.
- **Compartir…** (también por AirDrop), **Editar etiquetas del Finder…** y **Copiar ruta**.
- Acciones rápidas para imágenes y PDF: girar, convertir a JPEG o PNG y crear un PDF.

### Macros

- **Grabar macro** graba las teclas que pulsas en las ventanas de My Explorer; **Detener grabación** pide un nombre. Los clics no se graban.
- **Ejecutar macro** repite la macro seleccionada en la ventana del frente. La flecha de al lado lista las macros por nombre, para elegir una, cambiarle el nombre o eliminarla.
- En Opciones, elige si la macro guarda el intervalo entre las teclas o las ejecuta una tras otra, tan rápido como la app pueda seguir.
- Shift+1 a Shift+0 ejecutan las macros 1 a 10 en los elementos seleccionados.

### Panel de vista previa y visor multimedia

- El panel de vista previa muestra imágenes, vídeo y audio con controles de reproducción, PDF con paso de páginas y los demás tipos mediante Vista Rápida (Quick Look).
- Los vídeos AVI (H.264, HEVC o Motion JPEG, con sonido PCM, AAC o MP3) se reproducen en el panel de vista previa y en el visor, sin conversiones lentas.
- Los archivos Markdown se muestran con formato en el panel de vista previa (títulos, listas y listas de tareas, tablas, código con resaltado de sintaxis, notas al pie, imágenes de la misma carpeta), con un selector para ver el texto original. Las imágenes remotas no se descargan y los enlaces solo se abren con un clic.
- Los archivos de código y de configuración se muestran en color en el panel de vista previa. El JSON se reorganiza con sangría, con niveles que se contraen y un conmutador para ver el texto tal como está escrito; un archivo HTML se muestra como página, con los scripts desactivados y sin ningún acceso a la red, y un enlace a la web solo se abre después de que confirmes su dirección.
- Los archivos CSV y TSV se muestran como tabla, con el encabezado fijo mientras se desplazan las filas y un conmutador para ver el texto.
- ZIP, TAR, 7z, RAR y otros archivos comprimidos muestran la lista de lo que contienen, con tamaños y fechas, sin extraer nada. Los parches, subtítulos, listas de propiedades y cuadernos de Jupyter se muestran como texto legible; nada de un cuaderno se ejecuta.
- El visor abre imágenes, vídeos y audio en una ventana propia, avanza por los archivos de la carpeta con las flechas y permite un zoom del 1 % al 800 %.
- Las imágenes animadas (WebP, GIF, APNG) se reproducen.
- La reproducción automática de vídeos se puede desactivar en Opciones.

### Reconocimiento de texto (OCR)

- **Extraer texto…** de imágenes y PDF escaneados, con detección del idioma, para copiarlo o guardarlo como TXT.
- **Crear PDF con búsqueda…**, de archivo en archivo o por lotes de hasta 50.
- Todo se hace en el propio Mac.

### iCloud

- Estado de cada elemento de iCloud Drive en la lista: en el Mac, solo en línea, descargándose o subiéndose.
- Descargar un archivo con un clic, con el progreso en el icono, y **Eliminar descarga de este Mac**.
- Descargar todo el contenido de una carpeta o solo la selección, con confirmación cuando son muchos archivos y una reserva de espacio en disco que nunca se sobrepasa.

### Almacenamiento en la nube

- Amazon S3: conectar un bucket, navegar, copiar entre el Mac y la nube, mover, crear carpetas y eliminar. Las credenciales se guardan en Llaveros de macOS.
- Azure Blob Storage y Google Cloud Storage son experimentales.
- Servidores SFTP, con inicio de sesión por contraseña o por clave Ed25519 o ECDSA sin frase de contraseña, y la clave del servidor comprobada en la primera conexión: navegar, abrir, copiar y pegar o arrastrar entre el Mac y el servidor, crear carpetas, cambiar el nombre y eliminar. En el servidor, la eliminación es definitiva.
- Los archivos y carpetas de una nube o de un servidor se pueden arrastrar al Finder y a otras aplicaciones: el elemento se descarga donde se suelta.

### Carpetas protegidas

- **Proteger carpeta…** guarda una carpeta en una bóveda cifrada con AES-256 que se abre con contraseña. Una vez abierta, es una carpeta normal en su propio lugar, para My Explorer y para las demás aplicaciones.
- Bloqueo automático al bloquear la sesión, al entrar en reposo y al salir, y, si quieres, tras un tiempo sin uso (Opciones › General). Un botón en la barra de estado bloquea la carpeta en la que estás.
- **Abrir con Touch ID**, opcional para cada carpeta.
- Si otra aplicación tiene abierto un archivo de la carpeta, My Explorer avisa antes de bloquear.
- Una contraseña maestra opcional abre todas las carpetas. Si la olvidas, puedes crear otra y vincular las carpetas a ella con la contraseña de cada una.

### Git

- Marcas de estado en los archivos de un repositorio local y la rama en la barra de estado.
- **Ver cambios** y **Ver historial**, preparar y retirar archivos, commit, cambiar de rama, fetch, pull y push, con el Git instalado en el Mac. Las acciones se ejecutan en Terminal o, si lo prefieres, dentro del propio My Explorer (Opciones › Integraciones).

### Volúmenes y red

- Expulsar discos, **Conectar al servidor…** por SMB, NFS, WebDAV o FTP (solo lectura) e importar fotos de un iPhone o iPad.
- El grupo **Red** del árbol encuentra los servidores de archivos de la red local, y un clic conecta.

### Opciones y apariencia

- Restaurar las pestañas o la última carpeta al abrir, confirmar las eliminaciones, expandir el árbol hasta la carpeta abierta e idioma de la interfaz.
- En la primera apertura de cada día, la app comprueba que sigue teniendo el acceso total al disco, que necesita para eliminar en iCloud Drive, y explica cómo volver a activarlo.
- Tamaños de letra independientes para el árbol, la lista, los menús y las barras. Tema claro u oscuro, según el sistema.
- Actualizaciones: la aplicación puede buscar nuevas versiones al abrirse e instalar la que aceptes.
- Disponible en portugués, inglés, español, francés, alemán, japonés, coreano e italiano, con cambio inmediato.

### Automatización

- Una línea de comandos y un servidor MCP permiten que un asistente de IA trabaje en las carpetas que autorices, durante 24 horas. Experimental y desactivado por defecto: **Opciones → Integraciones → Conectar un asistente de IA**.

## Atajos

Los atajos con Ctrl funcionan como ya los conoces, también en los campos de texto; sus equivalentes con ⌘ también.

| Teclas | Acción |
| --- | --- |
| Ctrl+T / Ctrl+W | Abrir o cerrar una pestaña |
| ⌘N | Nueva ventana |
| Ctrl+Tab / Ctrl+Shift+Tab | Pestaña siguiente o anterior |
| Ctrl+L | Editar la dirección |
| Ctrl+F / F3 | Filtrar la carpeta actual |
| ⇧⌘F | Buscar archivos |
| Ctrl+X / Ctrl+C / Ctrl+V | Cortar, copiar y pegar |
| Ctrl+Z | Deshacer la última operación |
| Ctrl+A | Seleccionar todo |
| F2 | Cambiar nombre |
| Espacio | Vista rápida |
| ⌘D | Duplicar |
| ⌃⌘A | Crear acceso directo |
| Shift+1 a Shift+0 | Ejecutar las macros 1 a 10 |
| Del (Fn+⌫) | Eliminar la selección |
| Enter / Backspace | Abrir el elemento o volver atrás |
| Option+← / → / ↑ | Atrás, adelante o subir |
| F5 / Ctrl+R | Actualizar |
| Ctrl+Shift+N | Nueva carpeta |
| Option+Enter | Propiedades |
| Ctrl++ / Ctrl+- | Aumentar o reducir el tamaño de letra |
| ⌘ , | Opciones |

## Parte de la suite My

My Explorer forma parte de la suite My: cuatro aplicaciones para macOS sencillas y directas, con los menús y los atajos de siempre.

- **My Explorer** (este repositorio): gestor de archivos.
- **[My Notepad](https://github.com/leoars/My-Notepad/blob/main/docs/readme/es.md)**: editor de texto sencillo. Con él instalado, el doble clic en un archivo .txt abre el texto en My Notepad, y el menú contextual incorpora **Editar con My Notepad**.
- **[My Paint](https://github.com/leoars/my-paint/blob/main/docs/readme/es.md)**: editor de imágenes sencillo. Con él instalado, el menú contextual de las imágenes incorpora **Editar con My Paint**.
- **[My Calc](https://github.com/leoars/my-calc/blob/main/docs/readme/es.md)**: calculadora sencilla.
- **[My Suite](https://github.com/leoars/my-suite/blob/main/docs/readme/es.md)**: el instalador que reúne las cuatro aplicaciones, con la opción de elegir cuáles instalar.

## Instalar desde el código fuente

Necesitas un Mac con macOS 14 o posterior y Xcode con Swift 6. Abre Terminal en la carpeta que contiene `Package.swift` y ejecuta los dos comandos siguientes. Para generar una aplicación universal para Apple Silicon e Intel, define `MY_EXPLORER_ARCHITECTURES='arm64 x86_64'` antes del comando de compilación.

```sh
bash scripts/build-app.sh release
open "dist/My Explorer.app"
```

Para instalarla, cierra la aplicación y copia `dist/My Explorer.app` en Aplicaciones. También puedes abrir `Package.swift` en Xcode. La compilación local usa firma ad hoc por defecto.

## Probar y contribuir

Ejecuta las pruebas de Swift y, en una sesión gráfica desbloqueada, las pruebas de interfaz. Para informar de un problema, indica la versión de macOS, la arquitectura del Mac, los pasos para reproducirlo y el resultado esperado. Usa archivos de ejemplo.

```sh
swift test
bash scripts/smoke-test.sh
```

Distribuido bajo la [licencia Apache 2.0](LICENSE). Las atribuciones de las bibliotecas incluidas están en los [avisos de terceros](THIRD_PARTY_NOTICES.md).
