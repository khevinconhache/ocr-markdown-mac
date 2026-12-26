#!/bin/bash
# ============================================================
#   Convertidor a Markdown  —  haz doble clic para abrir la app
# ============================================================
cd "$(dirname "$0")" || exit 1

echo ""
echo "============================================================"
echo "   Convertidor a Markdown"
echo "============================================================"
echo ""

# --- Buscar un Python 3.10 o superior ---
find_python() {
  for c in python3.13 python3.12 python3.11 python3.10 \
           /opt/homebrew/bin/python3.13 /opt/homebrew/bin/python3.12 python3; do
    if command -v "$c" >/dev/null 2>&1; then
      ver=$("$c" -c 'import sys; print(sys.version_info[0]*100+sys.version_info[1])' 2>/dev/null)
      if [ -n "$ver" ] && [ "$ver" -ge 310 ]; then
        echo "$c"
        return 0
      fi
    fi
  done
  return 1
}

PYBIN=$(find_python)
if [ -z "$PYBIN" ]; then
  echo "  No encontre Python 3.10 o superior en tu Mac."
  echo "  Instalalo con este comando (copia y pega en Terminal):"
  echo ""
  echo "      brew install python@3.12"
  echo ""
  read -r -p "  Presiona Enter para cerrar."
  exit 1
fi

# --- Instalar la primera vez (o reparar si quedo incompleto) ---
NEED_INSTALL=0
if [ ! -d ".venv" ]; then
  NEED_INSTALL=1
elif ! ./.venv/bin/python -c "import markitdown, flask, replicate, fitz" >/dev/null 2>&1; then
  echo "  Completando la instalacion..."
  NEED_INSTALL=1
fi

if [ "$NEED_INSTALL" = "1" ]; then
  echo "  Primera vez: instalando lo necesario (1 a 3 minutos)."
  echo "  Necesitas conexion a internet. Por favor espera..."
  echo ""
  "$PYBIN" -m venv .venv || { echo "  Error creando el entorno."; read -r -p "  Enter para cerrar."; exit 1; }
  ./.venv/bin/python -m pip install --upgrade pip >/dev/null 2>&1
  ./.venv/bin/python -m pip install -r requirements.txt || { echo "  Error instalando."; read -r -p "  Enter para cerrar."; exit 1; }
  echo ""
  echo "  Instalacion completa."
fi

echo "  Iniciando la app..."
echo ""
exec ./.venv/bin/python app.py
