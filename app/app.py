#!/usr/bin/env python3
"""
Convertidor de archivos a Markdown (.md)
App local minimalista sobre Microsoft MarkItDown.
"""

import os
import re
import sys
import json
import socket
import logging
import tempfile
import threading
import time
import uuid
import webbrowser
from concurrent.futures import ThreadPoolExecutor, as_completed

from flask import Flask, request, jsonify, render_template

# Silenciar el ruido de pdfminer/PyMuPDF (advertencias de fuentes de PDFs raros,
# inofensivas) para que la terminal se mantenga limpia.
logging.getLogger("pdfminer").setLevel(logging.ERROR)
logging.getLogger("pdfplumber").setLevel(logging.ERROR)
try:
    import fitz
    fitz.TOOLS.mupdf_display_errors(False)
except Exception:
    pass

APP_DIR = os.path.dirname(os.path.abspath(__file__))
CONFIG_PATH = os.path.join(APP_DIR, "config.json")

app = Flask(__name__)
# Sin límite de tamaño de subida (herramienta local). Los documentos
# escaneados pueden pesar cientos de MB o más.
app.config["MAX_CONTENT_LENGTH"] = None

# Trabajos en segundo plano (para reportar avance folio por folio a la página).
JOBS = {}
JOBS_LOCK = threading.Lock()


# ----------------------------- Configuracion ------------------------------ #
def load_config():
    try:
        with open(CONFIG_PATH, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}


def save_config(cfg):
    with open(CONFIG_PATH, "w", encoding="utf-8") as f:
        json.dump(cfg, f)


# --------------------------- Conversión / OCR ------------------------------ #
IMAGE_EXTS = {
    ".png", ".jpg", ".jpeg", ".tif", ".tiff",
    ".bmp", ".webp", ".gif", ".heic", ".heif",
}
DEFAULT_MODEL = "datalab-to/marker"

# PDFs escaneados grandes: se dividen en partes antes de enviarlas a Replicate
# (su API de archivos tiene límite de tamaño) y luego se unen los resultados.
MAX_CHUNK_BYTES = 40 * 1024 * 1024  # ~40 MB por parte
MAX_CHUNK_PAGES = 100               # partes más grandes = menos "arranques" = más barato
MAX_PARALLEL = 6                    # cuántas partes se procesan a la vez
RETRY_ATTEMPTS = 3                  # reintentos por parte ante errores temporales


def get_token():
    return (load_config().get("replicate_token") or "").strip()


def get_model():
    return (load_config().get("replicate_model") or DEFAULT_MODEL).strip()


def get_force_ocr():
    """True por defecto: leer CADA folio como imagen (precisión máxima),
    ignorando la capa de texto incrustada (que en escaneos suele venir
    dañada: texto pegado, '(cid:..)', folios escaneados vacíos)."""
    return bool(load_config().get("force_ocr", True))


def markitdown_convert(path):
    """Conversión directa, gratis (Word, Excel, PowerPoint, PDF con texto, etc.)."""
    from markitdown import MarkItDown
    md = MarkItDown(enable_plugins=False)
    if hasattr(md, "convert_local"):
        res = md.convert_local(path)
    else:
        res = md.convert(path)
    return res.text_content or ""


def _clean_marker_markdown(text, page_offset=0):
    """Marker (con paginate) separa páginas con '{N}-----'. Lo volvemos un
    encabezado de página legible. page_offset renumera al unir varias partes."""
    if not text:
        return ""
    text = re.sub(
        r"^\s*\{(\d+)\}-{2,}\s*$",
        lambda m: f"\n---\n\n## Página {int(m.group(1)) + 1 + page_offset}\n",
        text,
        flags=re.MULTILINE,
    )
    text = re.sub(r"\n{3,}", "\n\n", text)
    return text.strip()


def _client_and_ref(token, model):
    """Crea el cliente de Replicate y resuelve 'owner/name:version'.
    Fijar la versión usa el endpoint universal de predicciones y evita el 404."""
    import replicate
    client = replicate.Client(api_token=token)
    if ":" in model:
        ref = model
    else:
        ref = f"{model}:{client.models.get(model).latest_version.id}"
    return client, ref


def _marker_run(client, ref, file_path, force_ocr=False):
    """Una corrida de Marker; devuelve el markdown CRUDO (con separadores {N}).
    force_ocr=True hace que lea cada página como imagen (ignora el texto incrustado)."""
    with open(file_path, "rb") as fh:
        output = client.run(
            ref,
            input={
                "file": fh,
                "mode": "fast",
                "paginate": True,
                "force_ocr": force_ocr,
                # No extraer imágenes: queremos el TEXTO (más limpio y más barato).
                "disable_image_extraction": True,
            },
        )
    if isinstance(output, dict):
        return output.get("markdown") or ""
    return getattr(output, "markdown", "") or ""


def _marker_run_retry(client, ref, file_path, force_ocr, attempts=RETRY_ATTEMPTS):
    """Marker con reintentos ante errores transitorios (500, red, timeouts)."""
    last = None
    for i in range(attempts):
        try:
            return _marker_run(client, ref, file_path, force_ocr)
        except Exception as e:
            last = e
            if i < attempts - 1:
                time.sleep(3 * (i + 1))  # espera creciente entre reintentos
    raise last


def ocr_image(token, model, image_path, ext):
    """OCR de una imagen. Marker acepta .png/.jpg; otros formatos se convierten a PNG."""
    src, tmp_extra = image_path, None
    if ext.lower() not in (".png", ".jpg", ".jpeg"):
        from PIL import Image
        t = tempfile.NamedTemporaryFile(delete=False, suffix=".png")
        t.close()
        Image.open(image_path).convert("RGB").save(t.name, "PNG")
        src, tmp_extra = t.name, t.name
    try:
        client, ref = _client_and_ref(token, model)
        return _clean_marker_markdown(_marker_run_retry(client, ref, src, True))
    finally:
        if tmp_extra:
            try:
                os.unlink(tmp_extra)
            except Exception:
                pass


def pdf_is_scanned(pdf_path):
    """True si el PDF parece escaneado (poco o nada de texto seleccionable)."""
    try:
        import fitz  # PyMuPDF
        doc = fitz.open(pdf_path)
        n = doc.page_count
        if n == 0:
            doc.close()
            return False
        total = sum(len(page.get_text("text").strip()) for page in doc)
        doc.close()
        return (total / n) < 50
    except Exception:
        return False


def ocr_pdf(token, model, pdf_path, force_ocr=False, progress_cb=None):
    """OCR de un PDF. Si es grande, lo divide en partes y las procesa EN PARALELO,
    con reintentos por parte y tolerancia a fallos (si una parte no se puede, se
    marca y se continúa). progress_cb(folios_listos, folios_totales) reporta avance."""
    import fitz
    client, ref = _client_and_ref(token, model)
    size = os.path.getsize(pdf_path)
    doc = fitz.open(pdf_path)
    n = doc.page_count
    if progress_cb:
        progress_cb(0, n)

    # Suficientemente pequeño: una sola corrida (con reintentos).
    if size <= MAX_CHUNK_BYTES and n <= MAX_CHUNK_PAGES:
        doc.close()
        out = _clean_marker_markdown(_marker_run_retry(client, ref, pdf_path, force_ocr))
        if progress_cb:
            progress_cb(n, n)
        return out

    # Grande: dividir en partes (escritas a disco una sola vez).
    avg_page = max(1, size // max(1, n))
    per_chunk = max(1, min(MAX_CHUNK_PAGES, int(MAX_CHUNK_BYTES // avg_page)))
    chunks = []  # (indice, offset, num_paginas, ruta_temporal)
    start = 0
    idx = 0
    while start < n:
        end = min(n, start + per_chunk)
        sub = fitz.open()
        sub.insert_pdf(doc, from_page=start, to_page=end - 1)
        tmp = tempfile.NamedTemporaryFile(delete=False, suffix=".pdf")
        tmp.close()
        sub.save(tmp.name, deflate=True, garbage=3)
        sub.close()
        chunks.append((idx, start, end - start, tmp.name))
        start = end
        idx += 1
    doc.close()

    def work(ch):
        i, offset, pages, path = ch
        try:
            raw = _marker_run_retry(client, ref, path, force_ocr)
            return i, _clean_marker_markdown(raw, page_offset=offset)
        except Exception as e:
            # No abortar todo por una parte: dejar marca y seguir.
            return i, (f"\n---\n\n## Página {offset + 1} en adelante\n\n"
                       f"*[No se pudo leer esta parte automáticamente. "
                       f"Detalle: {e}]*")
        finally:
            try:
                os.unlink(path)
            except Exception:
                pass

    results = [None] * len(chunks)
    done_pages = 0
    with ThreadPoolExecutor(max_workers=MAX_PARALLEL) as ex:
        futs = {ex.submit(work, ch): ch for ch in chunks}
        for fut in as_completed(futs):
            i, md = fut.result()
            results[i] = md
            done_pages += futs[fut][2]  # páginas de esa parte
            if progress_cb:
                progress_cb(min(done_pages, n), n)
    return "\n\n".join(p for p in results if p)


# -------------------------------- Rutas ------------------------------------ #
@app.route("/")
def index():
    return render_template("index.html")


@app.route("/api/settings", methods=["GET"])
def get_settings():
    cfg = load_config()
    return jsonify(
        has_token=bool(cfg.get("replicate_token")),
        model=cfg.get("replicate_model", DEFAULT_MODEL),
        force_ocr=bool(cfg.get("force_ocr", True)),
    )


@app.route("/api/settings", methods=["POST"])
def set_settings():
    data = request.get_json(force=True, silent=True) or {}
    cfg = load_config()

    token = (data.get("replicate_token") or "").strip()
    if token == "__CLEAR__":
        cfg.pop("replicate_token", None)
    elif token:
        cfg["replicate_token"] = token

    if data.get("model"):
        cfg["replicate_model"] = str(data["model"]).strip()

    if "force_ocr" in data:
        cfg["force_ocr"] = bool(data["force_ocr"])

    save_config(cfg)
    return jsonify(
        ok=True,
        has_token=bool(cfg.get("replicate_token")),
        model=cfg.get("replicate_model", DEFAULT_MODEL),
        force_ocr=bool(cfg.get("force_ocr", True)),
    )


def _purge_old_jobs(max_age=1800):
    """Limpia trabajos viejos (más de 30 min) para no acumular memoria."""
    now = time.time()
    with JOBS_LOCK:
        for jid in [k for k, v in JOBS.items() if now - v.get("created", now) > max_age]:
            JOBS.pop(jid, None)


def _process_job(job_id, name, ext, tmp_path, token, model, force):
    """Convierte el archivo en segundo plano, actualizando el avance."""
    def cb(done, total):
        with JOBS_LOCK:
            if job_id in JOBS:
                JOBS[job_id]["done"] = done
                JOBS[job_id]["total"] = total

    try:
        if token and ext in IMAGE_EXTS:
            cb(0, 1)
            text = ocr_image(token, model, tmp_path, ext)
            method = "OCR de imagen"
            cb(1, 1)
        elif token and ext == ".pdf" and (force or pdf_is_scanned(tmp_path)):
            text = ocr_pdf(token, model, tmp_path, force_ocr=force, progress_cb=cb)
            method = "OCR de cada folio" if force else "OCR de PDF escaneado"
        else:
            cb(0, 1)
            text = markitdown_convert(tmp_path)
            method = "conversión directa"
            cb(1, 1)

        out_name = os.path.splitext(os.path.basename(name))[0] + ".md"
        with JOBS_LOCK:
            JOBS[job_id]["status"] = "done"
            JOBS[job_id]["result"] = {
                "name": name, "out": out_name, "ok": True,
                "markdown": text, "method": method,
            }
    except Exception as e:
        with JOBS_LOCK:
            JOBS[job_id]["status"] = "error"
            JOBS[job_id]["error"] = str(e) or e.__class__.__name__
    finally:
        try:
            os.unlink(tmp_path)
        except Exception:
            pass


@app.route("/api/convert", methods=["POST"])
def convert():
    files = request.files.getlist("files")
    if not files:
        return jsonify(error="sin archivos"), 400

    f = files[0]
    name = f.filename or "archivo"
    ext = os.path.splitext(name)[1].lower()
    tmp = tempfile.NamedTemporaryFile(delete=False, suffix=ext)
    tmp_path = tmp.name
    tmp.close()
    f.save(tmp_path)

    _purge_old_jobs()
    job_id = uuid.uuid4().hex
    with JOBS_LOCK:
        JOBS[job_id] = {"status": "processing", "done": 0, "total": 0,
                        "name": name, "created": time.time()}

    threading.Thread(
        target=_process_job,
        args=(job_id, name, ext, tmp_path, get_token(), get_model(), get_force_ocr()),
        daemon=True,
    ).start()
    return jsonify(job_id=job_id)


@app.route("/api/progress/<job_id>", methods=["GET"])
def progress(job_id):
    with JOBS_LOCK:
        job = JOBS.get(job_id)
        if not job:
            return jsonify(status="error", error="Trabajo no encontrado"), 404
        resp = {"status": job["status"], "done": job.get("done", 0),
                "total": job.get("total", 0)}
        if job["status"] == "done":
            resp["result"] = job.get("result")
        elif job["status"] == "error":
            resp["error"] = job.get("error")
    return jsonify(resp)


# ------------------------------ Arranque ----------------------------------- #
def find_free_port(start=8765, tries=20):
    for p in range(start, start + tries):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            if s.connect_ex(("127.0.0.1", p)) != 0:
                return p
    return start


def open_browser_later(url):
    time.sleep(1.3)
    try:
        webbrowser.open(url)
    except Exception:
        pass


def main():
    env_port = os.environ.get("PORT")
    port = int(env_port) if env_port else find_free_port()
    url = f"http://127.0.0.1:{port}"

    print("\n" + "=" * 52)
    print("  El convertidor a Markdown esta corriendo")
    print("  Abriendo en tu navegador:  " + url)
    print("  Para cerrar: presiona Ctrl+C o cierra esta ventana.")
    print("=" * 52 + "\n")

    if os.environ.get("MITD_NO_BROWSER") != "1":
        threading.Thread(target=open_browser_later, args=(url,), daemon=True).start()

    # use_reloader=False evita que se abra dos veces y duplique el proceso.
    app.run(host="127.0.0.1", port=port, debug=False, use_reloader=False, threaded=True)


if __name__ == "__main__":
    main()
