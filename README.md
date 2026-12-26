# OCR y Markdown para Mac

Convierte documentos a Markdown y lee escaneos con el reconocimiento de texto que ya trae macOS (Vision). La lectura ocurre en la Mac: no hay que bajar modelos ni subir archivos.

## Qué trae

- **`ocr_pdf`**: lee un PDF página por página. Usa el texto del propio PDF cuando existe y solo reconoce las páginas escaneadas.
- **`ocr_imagen`**: lee fotos y capturas (png, jpg, heic, tiff).
- **`convertir_a_markdown.zsh`**: convierte PDF, Word, Excel, PowerPoint, HTML, EPUB y CSV con [Microsoft MarkItDown](https://github.com/microsoft/markitdown), y pasa las imágenes por el OCR. Nunca sobrescribe un `.md` y borra las conversiones vacías.
- **`app/`**: una página local para arrastrar archivos y bajarlos en Markdown.

El motor de reconocimiento es de Apple. Lo construido acá es lo que va alrededor: el orden de lectura, el cotejo de cifras, el enderezado de fotos y el trabajo en paralelo.

## Lo que hace distinto

- **Tablas torcidas.** Ordena el texto según el ángulo real de cada línea, así una tabla fotografiada de lado sale fila por fila.
- **Avisa cuando duda de una cifra.** Compara cada número con otras lecturas de la misma línea y, si no coinciden, lo marca: `8106 [¿6106?]`. También revisa que fechas, horas, teléfonos, cédulas e IBAN tengan sentido.
- **Endereza fotos** de hojas sobre un fondo oscuro.
- **Trabaja en paralelo** con varios procesos, con la misma salida sin importar cuántos sean.

En un banco propio, el cotejo marcó 59 de 64 cifras erradas en páginas dañadas a propósito, con menos de una marca por cada 100 cifras en páginas limpias. En fotocopias reales marca bastante más, y una marca no siempre es un error.

## Qué necesita

macOS con las herramientas de Xcode (`xcode-select --install`) y Python 3.11, 3.12 o 3.13.

```bash
./instalar.zsh
```

## Uso

```bash
./ocr_pdf escaneo.pdf > escaneo.txt
./ocr_pdf escaneo.pdf --estricto            # marca también lo que tiene confianza baja
./ocr_imagen foto.heic
./convertir_a_markdown.zsh informe.docx
./convertir_a_markdown.zsh --lote carpeta/
```

`ocr_pdf` anota de dónde salió cada página: `<<<PAGINA 3 OCR>>>`, `NATIVO` o `VACIA`. Si creás `expedientes_conocidos.txt` con números de expediente (formato `NN-NNNNNN-NNNN-XX`, uno por renglón), también coteja contra esa lista.

La página se abre con doble clic en `app/MarkItDown.command`. Trae una opción de OCR en la nube con Replicate que viene apagada: **si ponés un token, esos archivos salen de tu Mac**.

Limitaciones: las páginas a dos columnas se intercalan por fila, y el texto reconocido siempre hay que compararlo con el original.

Hecho por Casa Sánchez Zamora con [Claude Code](https://claude.com/claude-code).
