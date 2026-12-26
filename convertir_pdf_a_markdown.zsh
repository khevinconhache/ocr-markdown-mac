#!/bin/zsh

set -euo pipefail

MARKITDOWN_BIN="${0:A:h}/.venv/bin/markitdown"

if [[ $# -lt 1 || $# -gt 2 ]]; then
  print -u2 "Uso: convertir_pdf_a_markdown.zsh <entrada.pdf> [salida.md]"
  exit 64
fi

entrada_pdf="$1"
salida_md="${2:-${entrada_pdf:r}.md}"

if [[ ! -f "$entrada_pdf" ]]; then
  print -u2 "No existe el PDF de entrada: $entrada_pdf"
  exit 66
fi

if [[ "${entrada_pdf:e:l}" != "pdf" ]]; then
  print -u2 "La entrada debe ser un archivo PDF: $entrada_pdf"
  exit 65
fi

if [[ ! -x "$MARKITDOWN_BIN" ]]; then
  print -u2 "Microsoft MarkItDown no está disponible en: $MARKITDOWN_BIN"
  exit 69
fi

if [[ -e "$salida_md" ]]; then
  print -u2 "El destino ya existe; no se sobrescribe: $salida_md"
  exit 73
fi

"$MARKITDOWN_BIN" "$entrada_pdf" -o "$salida_md"

if [[ ! -s "$salida_md" ]]; then
  print -u2 "MarkItDown no produjo una salida sustantiva: $salida_md"
  exit 74
fi

print "Conversión completada con Microsoft MarkItDown: $salida_md"
