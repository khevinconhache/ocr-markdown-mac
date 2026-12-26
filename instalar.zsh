#!/bin/zsh
# Compila los dos lectores OCR e instala Microsoft MarkItDown en un entorno propio.
set -e
cd ${0:A:h}
PY=""; for p in python3.13 python3.12 python3.11; do command -v $p >/dev/null && { PY=$p; break; }; done
[[ -n $PY ]] || { print -u2 "Falta Python 3.11, 3.12 o 3.13: brew install python@3.13"; exit 69 }
swiftc -O ocr_pdf.swift -o ocr_pdf
swiftc -O ocr_imagen.swift -o ocr_imagen
[[ -d .venv ]] || $PY -m venv .venv
.venv/bin/python -m pip install -q "markitdown[pdf,docx,xlsx,xls,pptx]==0.1.7"
print "Listo."
