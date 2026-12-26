#!/bin/zsh
#
# Convierte a Markdown cualquier documento que MarkItDown entienda: PDF, Word,
# Excel, PowerPoint, HTML, EPUB, CSV y las imagenes con texto (que pasan por OCR).
#
# Generaliza `convertir_pdf_a_markdown.zsh`, que sigue existiendo para el caso
# de un PDF suelto. Sirve para que ningun documento de
# una carpeta quede sin una version legible y buscable.
#
# Conserva SIEMPRE el original, nunca sobrescribe un .md existente y verifica
# que la salida sea sustantiva: una conversion vacia se borra y se reporta como
# fallo, porque un .md vacio miente sobre lo que hay dentro del documento.
#
# Uso:
#   convertir_a_markdown.zsh <entrada> [salida.md]
#   convertir_a_markdown.zsh --lote <carpeta>     # recursivo, salvo la raiz de Downloads
#
# Salida en modo lote: una linea por archivo con OK, EXISTE, VACIO o ERROR.

set -uo pipefail

AQUI="${0:A:h}"
MARKITDOWN_BIN="$AQUI/.venv/bin/markitdown"

# Extensiones que MarkItDown convierte con provecho. Las imagenes van al final
# porque dependen de OCR y su resultado es el mas incierto.
EXTENSIONES=(pdf docx doc xlsx xls pptx ppt html htm epub csv rtf odt png jpg jpeg tiff heic bmp)

# Un .md de menos de este tamano no aporta nada: normalmente significa que el
# PDF era una imagen sin texto o que la conversion fallo en silencio.
MINIMO_BYTES=48

if [[ ! -x "$MARKITDOWN_BIN" ]]; then
  print -u2 "Microsoft MarkItDown no está disponible en: $MARKITDOWN_BIN"
  exit 69
fi

IMAGENES=(png jpg jpeg tiff heic bmp)
OCR_BIN="$AQUI/ocr_imagen"

convertir_uno() {
  local entrada="$1"
  local salida="${2:-${entrada:r}.md}"
  local ext="${entrada:e:l}"

  [[ -f "$entrada" ]] || { print "ERROR    $entrada (no existe)"; return 66; }
  if [[ -e "$salida" ]]; then
    print "EXISTE   ${salida:t}"
    return 0
  fi

  # Las imagenes van por Vision, el OCR de la propia Mac: MarkItDown solo las
  # describiria con un modelo externo, y aqui nada debe salir del equipo.
  if [[ " ${IMAGENES[*]} " == *" $ext "* ]]; then
    if [[ ! -x "$OCR_BIN" ]]; then
      print "ERROR    ${entrada:t} (falta ocr_imagen; compilar con swiftc)"
      return 69
    fi
    local texto
    texto=$("$OCR_BIN" "$entrada" 2>/dev/null)
    if [[ -z "${texto// }" ]]; then
      print "VACIO    ${entrada:t} (imagen sin texto reconocible)"
      return 75
    fi
    {
      print "# ${entrada:t:r}"
      print ""
      print "> Texto reconocido por OCR (Vision, local) desde la imagen"
      print "> \`${entrada:t}\`. La imagen original es la fuente; esto es una"
      print "> transcripción para poder leerla y buscarla."
      print ""
      print -- "$texto"
    } > "$salida"
    print "OCR      ${salida:t} ($(wc -c < "$salida" | tr -d ' ') bytes)"
    return 0
  fi

  if ! "$MARKITDOWN_BIN" "$entrada" -o "$salida" 2>/dev/null; then
    [[ -e "$salida" ]] && rm -f "$salida"
    print "ERROR    ${entrada:t}"
    return 74
  fi

  local bytes
  bytes=$(wc -c < "$salida" | tr -d ' ')
  if (( bytes < MINIMO_BYTES )); then
    rm -f "$salida"
    print "VACIO    ${entrada:t} (sin texto extraíble; probablemente escaneo sin OCR)"
    return 75
  fi

  print "OK       ${salida:t} (${bytes} bytes)"
  return 0
}

if [[ "${1:-}" == "--lote" ]]; then
  carpeta="${2:-}"
  [[ -d "$carpeta" ]] || { print -u2 "Uso: convertir_a_markdown.zsh --lote <carpeta>"; exit 64 }
  patron=""
  for e in $EXTENSIONES; do patron="${patron}${patron:+|}${e}"; done

  ok=0; existe=0; vacio=0; error=0
  # En la raiz de Descargas el lote cubre solo el primer nivel, para no
  # recorrer sin querer todo lo que haya debajo. En cualquier otra carpeta es
  # recursivo.
  tipos_find=(-type f -print0)
  if [[ "${carpeta:A}" == "$HOME/Downloads" ]]; then
    tipos_find=(-maxdepth 1 -type f -print0)
  fi

  # -print0 y read -d para sobrevivir a nombres con espacios y acentos.
  while IFS= read -r -d '' f; do
    ext="${f:e:l}"
    [[ " ${EXTENSIONES[*]} " == *" $ext "* ]] || continue
    [[ "${f:t}" == .* || "${f:t}" == ~\$* ]] && continue
    salida="${f:r}.md"
    resultado=$(convertir_uno "$f" "$salida")
    print "$resultado"
    case "$resultado" in
      OK*|OCR*) (( ok++ )) ;;
      EXISTE*) (( existe++ )) ;;
      VACIO*)  (( vacio++ )) ;;
      *)       (( error++ )) ;;
    esac
  done < <(find "$carpeta" $tipos_find)

  print ""
  print "Resumen: $ok convertidos · $existe ya existían · $vacio sin texto extraíble · $error con error"
  exit 0
fi

if [[ $# -lt 1 || $# -gt 2 ]]; then
  print -u2 "Uso: convertir_a_markdown.zsh <entrada> [salida.md]"
  print -u2 "     convertir_a_markdown.zsh --lote <carpeta>"
  exit 64
fi

convertir_uno "$1" "${2:-}"
