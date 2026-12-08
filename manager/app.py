#!/usr/bin/env python3
# =============================================================================
#  LlamaCpp-Proxmox – Manager (FastAPI)
#
#  Kleine Verwaltungsschicht um llama-server:
#    • liefert die React/Vite-UI aus (web-dist)
#    • proxied Chat-Streams an llama-server (SSE, ohne Pufferung)
#    • verwaltet GGUF-Modelle: Download (mit Fortschritt), Aktivieren, Löschen
#    • zeigt Systemwerte und Log-Auszüge (journalctl)
#
#  llama-server selbst lauscht NUR auf 127.0.0.1:18080. Nach außen ist
#  ausschließlich dieser Manager auf 0.0.0.0:9931 sichtbar.
# =============================================================================

from __future__ import annotations

import asyncio
import json
import os
import re
import shutil
import subprocess
import time
import uuid
from pathlib import Path
from typing import Any, Dict, Optional

import httpx
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from pydantic import BaseModel, Field

MANAGER_VERSION = "1.0.0"

APP_DIR = Path(os.environ.get("LLAMACPP_APP_DIR", "/opt/llamacpp"))
MODELS_DIR = Path(os.environ.get("LLAMACPP_MODELS_DIR", str(APP_DIR / "models")))
WEB_DIR = Path(os.environ.get("LLAMACPP_WEB_DIR", str(APP_DIR / "web-dist")))
BIN_DIR = Path(os.environ.get("LLAMACPP_BIN_DIR", str(APP_DIR / "bin")))
CONFIG_DIR = Path(os.environ.get("LLAMACPP_CONFIG_DIR", "/etc/llamacpp"))
ENV_FILE = Path(os.environ.get("LLAMACPP_ENV_FILE", str(CONFIG_DIR / "llama-server.env")))
LLAMA_UNIT = os.environ.get("LLAMACPP_UNIT", "llama-server")

LLAMA_HOST = os.environ.get("LLAMACPP_LLAMA_HOST", "127.0.0.1")
LLAMA_PORT = int(os.environ.get("LLAMACPP_LLAMA_PORT", "18080"))
LLAMA_BASE = f"http://{LLAMA_HOST}:{LLAMA_PORT}"

DEFAULT_CTX = int(os.environ.get("LLAMACPP_CTX", "8192"))
DEFAULT_THREADS = int(os.environ.get("LLAMACPP_THREADS", "0"))  # 0 = alle Kerne

app = FastAPI(title="LlamaCpp Manager", version=MANAGER_VERSION, docs_url=None, redoc_url=None)

# ── Hilfen ──────────────────────────────────────────────────────────────────
def read_env_file() -> Dict[str, str]:
    data: Dict[str, str] = {}
    if not ENV_FILE.exists():
        return data
    for raw in ENV_FILE.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        data[key.strip()] = value.strip().strip('"').strip("'")
    return data


def write_env_file(values: Dict[str, str]) -> None:
    """Schreibt die Env-Datei atomar (kein halb geschriebener Zustand)."""
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    merged = read_env_file()
    merged.update(values)
    order = ["MODEL_FILE", "MODEL_NAME", "CTX", "THREADS", "LLAMA_HOST", "LLAMA_PORT"]
    lines = ["# LlamaCpp-Proxmox – von der Verwaltungs-UI gepflegt", ""]
    seen = set()
    for key in order:
        if key in merged:
            lines.append(f"{key}={merged[key]}")
            seen.add(key)
    for key, value in merged.items():
        if key not in seen:
            lines.append(f"{key}={value}")
    tmp = ENV_FILE.with_suffix(".tmp")
    tmp.write_text("\n".join(lines) + "\n", encoding="utf-8")
    os.replace(tmp, ENV_FILE)


def model_files() -> list[Dict[str, Any]]:
    items: list[Dict[str, Any]] = []
    if not MODELS_DIR.is_dir():
        return items
    for path in sorted(MODELS_DIR.glob("*.gguf")):
        try:
            stat = path.stat()
        except OSError:
            continue
        items.append({"name": path.name, "size": stat.st_size, "mtime": int(stat.st_mtime)})
    return items


def resolve_model(name: str) -> Path:
    """Nur Dateinamen im MODELS_DIR zulassen (keine Pfad-Tricks)."""
    base = os.path.basename(name or "")
    if not base.endswith(".gguf") or base != name:
        raise HTTPException(status_code=400, detail="Ungültiger Modellname")
    path = MODELS_DIR / base
    if not path.exists():
        raise HTTPException(status_code=404, detail=f"Modell nicht gefunden: {base}")
    return path


def run(cmd: list[str], timeout: int = 20) -> tuple[int, str]:
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, check=False)
        return proc.returncode, (proc.stdout or "") + (proc.stderr or "")
    except FileNotFoundError:
        return 127, f"{cmd[0]} nicht gefunden"
    except subprocess.TimeoutExpired:
        return 124, f"Timeout nach {timeout}s: {' '.join(cmd)}"


def journal_lines(unit: str, lines: int = 80) -> str:
    if not re.fullmatch(r"[A-Za-z0-9@_.-]+", unit):
        return "Ungültiger Unit-Name"
    rc, out = run(["journalctl", "-u", unit, "-n", str(max(1, min(lines, 500))), "--no-pager", "-o", "cat"], timeout=15)
    return out.strip() or f"(keine Ausgabe, exit {rc})"


def llama_version() -> Dict[str, str]:
    binary = BIN_DIR / "llama-server"
    if not binary.exists():
        return {"version": "unbekannt", "raw": "llama-server-Binary fehlt"}
    env = dict(os.environ)
    env["LD_LIBRARY_PATH"] = str(BIN_DIR)
    try:
        proc = subprocess.run([str(binary), "--version"], capture_output=True, text=True, timeout=20, env=env, check=False)
    except Exception as exc:  # noqa: BLE001 – Anzeige darf nie die UI killen
        return {"version": "unbekannt", "raw": str(exc)}
    raw = ((proc.stdout or "") + (proc.stderr or "")).strip()
    version = ""
    build = ""
    for line in raw.splitlines():
        if line.startswith("version:"):
            version = line.split(":", 1)[1].strip()
        if "build " in line and not build:
            match = re.search(r"build (\d+)", line)
            if match:
                build = match.group(1)
    return {"version": version or "unbekannt", "build": build, "raw": raw}


async def llama_health(timeout: float = 3.0) -> bool:
    try:
        async with httpx.AsyncClient(timeout=timeout) as client:
            res = await client.get(f"{LLAMA_BASE}/health")
            return res.status_code == 200
    except Exception:  # noqa: BLE001 – Health ist eine Momentaufnahme
        return False


def read_props() -> Dict[str, Any]:
    """/props liefert u.a. das geladene Modell (best effort)."""
    try:
        with httpx.Client(timeout=3.0) as client:
            res = client.get(f"{LLAMA_BASE}/props")
            if res.status_code == 200:
                return res.json()
    except Exception:  # noqa: BLE001
        pass
    return {}


def meminfo() -> Dict[str, int]:
    values: Dict[str, int] = {}
    try:
        for line in Path("/proc/meminfo").read_text().splitlines():
            key, _, rest = line.partition(":")
            if key in ("MemTotal", "MemAvailable"):
                values[key] = int(rest.strip().split()[0]) * 1024
    except Exception:  # noqa: BLE001
        pass
    return values


def uptime_seconds() -> Optional[int]:
    rc, out = run(["systemctl", "show", LLAMA_UNIT, "-p", "ActiveEnterTimestampMonotonic", "--value"], timeout=10)
    if rc != 0 or not out.strip():
        return None
    try:
        since_us = int(out.strip())
        now_us = int(Path("/proc/uptime").read_text().split()[0].split(".")[0]) * 1_000_000
        return max(0, (now_us - since_us) // 1_000_000)
    except Exception:  # noqa: BLE001
        return None


# ── Jobs (Download / Aktivierung) ──────────────────────────────────────────
JOBS: Dict[str, Dict[str, Any]] = {}


def new_job(kind: str, label: str) -> str:
    job_id = uuid.uuid4().hex[:12]
    JOBS[job_id] = {
        "id": job_id,
        "kind": kind,
        "label": label,
        "state": "running",
        "percent": 0.0,
        "message": "gestartet",
        "started": time.time(),
        "finished": None,
        "error": None,
    }
    return job_id


def job_update(job_id: str, **fields: Any) -> None:
    job = JOBS.get(job_id)
    if job:
        job.update(fields)


def job_done(job_id: str, message: str) -> None:
    job_update(job_id, state="done", percent=100.0, message=message, finished=time.time())


def job_fail(job_id: str, message: str) -> None:
    job_update(job_id, state="error", message=message, error=message, finished=time.time())


async def download_model(job_id: str, url: str, filename: str) -> None:
    """Lädt eine GGUF-Datei nach MODELS_DIR (mit Fortschritt, .part + rename)."""
    target = MODELS_DIR / filename
    part = target.with_suffix(target.suffix + ".part")
    try:
        MODELS_DIR.mkdir(parents=True, exist_ok=True)
        if target.exists() and target.stat().st_size > 0:
            job_done(job_id, f"{filename} ist bereits vorhanden")
            return
        job_update(job_id, message=f"verbinde mit {url.split('/')[2] if '://' in url else url} …")
        async with httpx.AsyncClient(timeout=httpx.Timeout(30.0, read=300.0), follow_redirects=True) as client:
            async with client.stream("GET", url) as res:
                if res.status_code != 200:
                    raise RuntimeError(f"HTTP {res.status_code} beim Download von {url}")
                total = int(res.headers.get("content-length") or 0)
                done = 0
                last_report = 0.0
                with part.open("wb") as handle:
                    async for chunk in res.aiter_bytes(1024 * 256):
                        handle.write(chunk)
                        done += len(chunk)
                        if total:
                            percent = min(99.0, done * 100.0 / total)
                            if percent - last_report >= 1.0:
                                last_report = percent
                                job_update(
                                    job_id,
                                    percent=round(percent, 1),
                                    message=f"{done / 1048576:.0f} / {total / 1048576:.0f} MB",
                                )
        if part.stat().st_size < 1024 * 1024:
            raise RuntimeError(f"Download zu klein ({part.stat().st_size} Bytes) – vermutlich eine Fehlerseite statt GGUF")
        os.replace(part, target)
        job_done(job_id, f"{filename} geladen ({target.stat().st_size / 1048576:.0f} MB)")
    except Exception as exc:  # noqa: BLE001
        try:
            part.unlink(missing_ok=True)
        except OSError:
            pass
        job_fail(job_id, f"Download fehlgeschlagen: {exc}")


async def restart_server(job_id: str) -> None:
    """Startet llama-server neu, ohne die Env-Datei anzufassen (Neustart-Knopf)."""
    try:
        job_update(job_id, percent=5.0, message="llama-server wird neu gestartet …")
        rc, out = run(["systemctl", "restart", LLAMA_UNIT], timeout=60)
        if rc != 0:
            raise RuntimeError(f"systemctl restart {LLAMA_UNIT} fehlgeschlagen (exit {rc}): {out.strip()}")
        started = time.time()
        while time.time() - started < 300:
            await asyncio.sleep(2)
            elapsed = int(time.time() - started)
            job_update(job_id, percent=min(95.0, 5.0 + elapsed * 0.5), message=f"lade Modell … ({elapsed}s)")
            if await llama_health(timeout=3.0):
                job_done(job_id, f"llama-server gesund (Ladezeit {elapsed}s)")
                return
        raise RuntimeError("llama-server wurde nicht gesund (300s). Log:\n" + journal_lines(LLAMA_UNIT, 40))
    except Exception as exc:  # noqa: BLE001
        job_fail(job_id, f"Neustart fehlgeschlagen: {exc}")


async def activate_model(job_id: str, filename: str) -> None:
    """Schreibt die Env-Datei, startet llama-server neu und wartet auf /health."""
    try:
        path = resolve_model(filename)
        threads = DEFAULT_THREADS or (os.cpu_count() or 4)
        write_env_file(
            {
                "MODEL_FILE": str(path),
                "MODEL_NAME": path.stem,
                "CTX": str(DEFAULT_CTX),
                "THREADS": str(threads),
            }
        )
        job_update(job_id, percent=5.0, message="llama-server wird neu gestartet …")
        rc, out = run(["systemctl", "restart", LLAMA_UNIT], timeout=60)
        if rc != 0:
            raise RuntimeError(f"systemctl restart {LLAMA_UNIT} fehlgeschlagen (exit {rc}): {out.strip()}")
        started = time.time()
        while time.time() - started < 300:
            await asyncio.sleep(2)
            elapsed = int(time.time() - started)
            job_update(job_id, percent=min(95.0, 5.0 + elapsed * 0.5), message=f"lade Modell … ({elapsed}s)")
            if await llama_health(timeout=3.0):
                job_done(job_id, f"{filename} aktiv (Ladezeit {elapsed}s)")
                return
        raise RuntimeError(
            "llama-server wurde nicht gesund (300s). Log:\n" + journal_lines(LLAMA_UNIT, 40)
        )
    except Exception as exc:  # noqa: BLE001
        job_fail(job_id, f"Aktivierung fehlgeschlagen: {exc}")


# ── API-Modelle ────────────────────────────────────────────────────────────
class DownloadRequest(BaseModel):
    url: str = Field(..., min_length=8)
    filename: str = Field("", max_length=200)


class ActivateRequest(BaseModel):
    filename: str = Field(..., min_length=1, max_length=200)


class ChatRequest(BaseModel):
    messages: list[dict] = Field(default_factory=list)
    temperature: float = 0.7
    max_tokens: int = 512
    top_p: float = 0.95


# ── Routen: Status ─────────────────────────────────────────────────────────
@app.get("/api/health")
async def api_health() -> Dict[str, Any]:
    env = read_env_file()
    return {
        "manager": "ok",
        "manager_version": MANAGER_VERSION,
        "llama": "ok" if await llama_health() else "down",
        "model": env.get("MODEL_FILE") or None,
        "ui": WEB_DIR.joinpath("index.html").exists(),
    }


@app.get("/api/status")
async def api_status() -> Dict[str, Any]:
    env = read_env_file()
    props = read_props()
    mem = meminfo()
    disk = shutil.disk_usage(str(APP_DIR))
    try:
        load1, load5, load15 = os.getloadavg()
    except OSError:
        load1 = load5 = load15 = 0.0
    healthy = await llama_health()
    model_path = Path(env.get("MODEL_FILE") or "")
    return {
        "manager_version": MANAGER_VERSION,
        "llama": {
            "healthy": healthy,
            "base": LLAMA_BASE,
            "version": llama_version(),
            "uptime": uptime_seconds(),
            "props_model": (props.get("model_path") or props.get("model") or ""),
            "n_ctx": props.get("default_generation_settings", {}).get("n_ctx"),
        },
        "active_model": {
            "file": env.get("MODEL_FILE") or "",
            "name": env.get("MODEL_NAME") or (model_path.stem if model_path.name else ""),
            "exists": model_path.exists() if env.get("MODEL_FILE") else False,
            "size": model_path.stat().st_size if model_path.exists() else 0,
        },
        "system": {
            "cpu_count": os.cpu_count(),
            "load": [round(load1, 2), round(load5, 2), round(load15, 2)],
            "mem_total": mem.get("MemTotal", 0),
            "mem_available": mem.get("MemAvailable", 0),
            "disk_total": disk.total,
            "disk_free": disk.free,
            "hostname": os.uname().nodename,
            "kernel": os.uname().release,
        },
        "config": {
            "ctx": env.get("CTX", str(DEFAULT_CTX)),
            "threads": env.get("THREADS", str(DEFAULT_THREADS or (os.cpu_count() or 4))),
            "models_dir": str(MODELS_DIR),
        },
    }


# ── Routen: Modelle ────────────────────────────────────────────────────────
@app.get("/api/models")
async def api_models() -> Dict[str, Any]:
    env = read_env_file()
    active = os.path.basename(env.get("MODEL_FILE") or "")
    return {
        "active": active,
        "models_dir": str(MODELS_DIR),
        "models": model_files(),
        "suggestions": [
            {
                "label": "Qwen3 1.7B (Q4_K_M, ~1,2 GB)",
                "url": "https://huggingface.co/ggml-org/Qwen3-1.7B-GGUF/resolve/main/Qwen3-1.7B-Q4_K_M.gguf",
                "filename": "Qwen3-1.7B-Q4_K_M.gguf",
            },
            {
                "label": "Qwen3 4B (Q4_K_M, ~2,5 GB)",
                "url": "https://huggingface.co/ggml-org/Qwen3-4B-GGUF/resolve/main/Qwen3-4B-Q4_K_M.gguf",
                "filename": "Qwen3-4B-Q4_K_M.gguf",
            },
            {
                "label": "Llama 3.2 3B Instruct (Q4_K_M, ~2 GB)",
                "url": "https://huggingface.co/bartowski/Llama-3.2-3B-Instruct-GGUF/resolve/main/Llama-3.2-3B-Instruct-Q4_K_M.gguf",
                "filename": "Llama-3.2-3B-Instruct-Q4_K_M.gguf",
            },
        ],
    }


@app.post("/api/models/download")
async def api_download(body: DownloadRequest) -> Dict[str, str]:
    url = body.url.strip()
    if not re.match(r"^https?://", url):
        raise HTTPException(status_code=400, detail="Nur http(s)-URLs werden akzeptiert")
    filename = body.filename.strip()
    if not filename:
        filename = os.path.basename(url.split("?")[0]) or "model.gguf"
    if not filename.endswith(".gguf"):
        filename += ".gguf"
    if not re.fullmatch(r"[A-Za-z0-9._+-]{1,200}\.gguf", filename):
        raise HTTPException(status_code=400, detail="Dateiname enthält unerlaubte Zeichen")
    job_id = new_job("download", filename)
    asyncio.create_task(download_model(job_id, url, filename))  # noqa: RUF006 – Job läuft bis Ende
    return {"job": job_id, "filename": filename}


@app.post("/api/models/activate")
async def api_activate(body: ActivateRequest) -> Dict[str, str]:
    resolve_model(body.filename)  # validiert früh, damit Fehler sofort ankommen
    job_id = new_job("activate", body.filename)
    asyncio.create_task(activate_model(job_id, body.filename))  # noqa: RUF006
    return {"job": job_id}


@app.delete("/api/models/{name}")
async def api_delete(name: str) -> Dict[str, str]:
    path = resolve_model(name)
    env = read_env_file()
    if os.path.basename(env.get("MODEL_FILE") or "") == path.name:
        raise HTTPException(status_code=409, detail="Modell ist aktiv – erst ein anderes aktivieren")
    path.unlink()
    return {"deleted": path.name}


@app.get("/api/jobs/{job_id}")
async def api_job(job_id: str) -> Dict[str, Any]:
    job = JOBS.get(job_id)
    if not job:
        raise HTTPException(status_code=404, detail="Job unbekannt")
    return job


@app.post("/api/server/restart")
async def api_restart() -> Dict[str, str]:
    job_id = new_job("restart", LLAMA_UNIT)
    asyncio.create_task(restart_server(job_id))  # noqa: RUF006
    return {"job": job_id}


@app.get("/api/logs")
async def api_logs(unit: str = LLAMA_UNIT, lines: int = 80) -> Dict[str, str]:
    return {"unit": unit, "text": journal_lines(unit, lines)}


# ── Routen: Chat (Proxy mit SSE-Durchreichung) ─────────────────────────────
async def proxy_request(request: Request, path: str) -> Any:
    """Reicht beliebige /v1-Aufrufe an llama-server durch (OpenAI-kompatibel)."""
    body = await request.body()
    headers = {
        key: value
        for key, value in request.headers.items()
        if key.lower() in ("content-type", "accept", "authorization")
    }
    timeout = httpx.Timeout(connect=10.0, read=None, write=60.0, pool=10.0)
    async with httpx.AsyncClient(timeout=timeout) as client:
        upstream = client.build_request(
            request.method,
            f"{LLAMA_BASE}/{path.lstrip('/')}",
            headers=headers,
            content=body or None,
            params=dict(request.query_params),
        )
        try:
            res = await client.send(upstream, stream=True)
        except httpx.HTTPError as exc:
            raise HTTPException(status_code=502, detail=f"llama-server nicht erreichbar: {exc}")
        response_headers = {}
        for key in ("content-type", "cache-control"):
            if key in res.headers:
                response_headers[key] = res.headers[key]
        response_headers["X-Accel-Buffering"] = "no"

        async def relay() -> Any:
            try:
                async for chunk in res.aiter_raw():
                    if await request.is_disconnected():
                        break
                    yield chunk
            finally:
                await res.aclose()

        return StreamingResponse(relay(), status_code=res.status_code, headers=response_headers)


@app.api_route("/v1/{path:path}", methods=["GET", "POST", "PUT", "DELETE", "OPTIONS"])
async def v1_proxy(request: Request, path: str) -> Any:
    return await proxy_request(request, f"v1/{path}")


@app.post("/api/chat")
async def api_chat(body: ChatRequest, request: Request) -> StreamingResponse:
    if not body.messages:
        raise HTTPException(status_code=400, detail="messages ist leer")
    payload: Dict[str, Any] = {
        "messages": body.messages,
        "temperature": body.temperature,
        "max_tokens": max(1, min(body.max_tokens, 8192)),
        "top_p": body.top_p,
        "stream": True,
    }
    env = read_env_file()
    if env.get("MODEL_NAME"):
        payload["model"] = env["MODEL_NAME"]

    async def stream() -> Any:
        timeout = httpx.Timeout(connect=10.0, read=None, write=30.0, pool=10.0)
        async with httpx.AsyncClient(timeout=timeout) as client:
            try:
                async with client.stream("POST", f"{LLAMA_BASE}/v1/chat/completions", json=payload) as res:
                    if res.status_code != 200:
                        detail = (await res.aread()).decode("utf-8", "replace")
                        yield f"data: {json.dumps({'error': f'HTTP {res.status_code}: {detail[:800]}'})}\n\n".encode()
                        return
                    async for chunk in res.aiter_raw():
                        if await request.is_disconnected():
                            break
                        yield chunk
            except httpx.HTTPError as exc:
                yield f"data: {json.dumps({'error': f'Verbindung zu llama-server fehlgeschlagen: {exc}'})}\n\n".encode()

    return StreamingResponse(
        stream(),
        media_type="text/event-stream",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )


@app.get("/health")
async def health_root() -> Dict[str, str]:
    """Pendant zu llama-servers /health – damit Reverse-Proxys/Checks ein Ziel haben."""
    return {"status": "ok" if await llama_health() else "degraded"}


# ── Statische UI ───────────────────────────────────────────────────────────
@app.get("/")
async def index() -> Any:
    target = WEB_DIR / "index.html"
    if not target.exists():
        return JSONResponse(
            status_code=503,
            content={"detail": "Web-UI fehlt (web-dist/index.html) – Installation unvollständig."},
        )
    return FileResponse(target, headers={"Cache-Control": "no-cache"})


@app.get("/{path:path}")
async def static_files(path: str) -> Any:
    # Nur innerhalb von WEB_DIR ausliefern (kein Path-Traversal).
    candidate = (WEB_DIR / path).resolve()
    try:
        candidate.relative_to(WEB_DIR.resolve())
    except ValueError:
        raise HTTPException(status_code=404, detail="nicht gefunden")
    if candidate.is_file():
        headers = {"Cache-Control": "public, max-age=31536000, immutable"} if path.startswith("assets/") else {}
        return FileResponse(candidate, headers=headers)
    # SPA-Fallback: unbekannte Pfade bekommen die index.html
    fallback = WEB_DIR / "index.html"
    if fallback.exists() and "." not in os.path.basename(path):
        return FileResponse(fallback, headers={"Cache-Control": "no-cache"})
    raise HTTPException(status_code=404, detail="nicht gefunden")
