"""GigaAM STT — HTTP-сервер распознавания речи (CPU-only).

Эндпоинты:
    POST /transcribe               загрузка аудио (wav/mp3/ogg/m4a/...) -> текст + сегменты
    POST /v1/audio/transcriptions  OpenAI-совместимый вариант (для STT-плагинов, напр. opencode-stt)
    GET  /health                   живость/готовность

Переменные окружения:
    GIGAAM_HOST        адрес бинда (по умолчанию 127.0.0.1)
    GIGAAM_PORT        порт (по умолчанию 8100)
    GIGAAM_MODEL       id модели onnx-asr (по умолчанию gigaam-v4-e2e-rnnt)
    GIGAAM_QUANT       квантование: int8/fp16 (по умолчанию int8)
    GIGAAM_THREADS     intra-op потоки onnxruntime (по умолчанию 8)
    GIGAAM_VAD_MAX_S   аудио короче этой длительности распознаётся без VAD (по умолчанию 25)
    GIGAAM_MAX_UPLOAD_MB  лимит размера загружаемого файла (по умолчанию 200)
    GIGAAM_API_TOKEN      секретный токен: если задан, /transcribe и /v1/audio/transcriptions
                          требуют заголовок "Authorization: Bearer <token>" (иначе 401).
                          /health и / остаются без авторизации.
"""

from __future__ import annotations

import asyncio
import logging
import os
import re
import secrets
import shutil
import subprocess
import tempfile
import time
import wave
from contextlib import asynccontextmanager
from pathlib import Path
from threading import Lock

import onnx_asr
import onnxruntime as ort
from fastapi import FastAPI, File, Form, Header, HTTPException, Query, UploadFile
from fastapi.responses import PlainTextResponse
from pydantic import BaseModel

MODEL_ID = os.environ.get("GIGAAM_MODEL", "gigaam-v4-e2e-rnnt")
QUANTIZATION = os.environ.get("GIGAAM_QUANT", "int8")
HOST = os.environ.get("GIGAAM_HOST", "127.0.0.1")
PORT = int(os.environ.get("GIGAAM_PORT", "8100"))
THREADS = int(os.environ.get("GIGAAM_THREADS", "8"))
VAD_DIRECT_MAX_S = float(os.environ.get("GIGAAM_VAD_MAX_S", "25"))
MAX_UPLOAD_MB = float(os.environ.get("GIGAAM_MAX_UPLOAD_MB", "200"))
API_TOKEN = os.environ.get("GIGAAM_API_TOKEN", "")

FFMPEG = shutil.which("ffmpeg")

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
log = logging.getLogger("gigaam-stt")

_state: dict = {}
_lock = Lock()


class AudioError(Exception):
    pass


def _load_models() -> None:
    if "asr" in _state:
        return
    sess = ort.SessionOptions()
    sess.intra_op_num_threads = THREADS
    log.info("loading model %s (%s) on CPU with %d threads", MODEL_ID, QUANTIZATION, THREADS)
    t0 = time.monotonic()
    asr = onnx_asr.load_model(
        MODEL_ID,
        quantization=QUANTIZATION or None,
        providers=["CPUExecutionProvider"],
        sess_options=sess,
    )
    vad = onnx_asr.load_vad("silero-vad")
    _state["asr"] = asr
    _state["vad"] = vad  # silero VAD отдельно: гейт тишины для коротких фрагментов
    _state["vad_model"] = asr.with_vad(vad)
    _state["languages"] = getattr(asr, "supported_languages", None)
    log.info("models loaded in %.1fs; languages=%s", time.monotonic() - t0, _state["languages"])


@asynccontextmanager
async def lifespan(app: FastAPI):
    await asyncio.to_thread(_load_models)
    yield


app = FastAPI(title="GigaAM STT", version="1.0", lifespan=lifespan)


class Segment(BaseModel):
    start: float
    end: float
    text: str


class TranscribeResponse(BaseModel):
    text: str
    segments: list[Segment]
    duration_s: float
    processing_s: float
    rtf: float | None  # длительность аудио / время обработки (>1 — быстрее реального времени)


def _convert_to_wav(src: Path, dst: Path) -> None:
    if FFMPEG is None:
        raise AudioError("ffmpeg not found on host")
    cmd = [
        FFMPEG, "-hide_banner", "-loglevel", "error", "-y",
        "-i", str(src),
        "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
        str(dst),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
    if proc.returncode != 0:
        raise AudioError((proc.stderr or "").strip() or "ffmpeg failed")


def _wav_duration(path: Path) -> float:
    with wave.open(str(path), "rb") as wf:
        return wf.getnframes() / float(wf.getframerate())


_SENT_END = re.compile(r"[.!?…]")


def _strip_final_dot(text: str) -> str:
    # GigaAM ставит точку и в конце короткой фразы; для диктовки из одного
    # предложения она не нужна — убираем. У текста из нескольких предложений
    # точку оставляем как есть.
    t = text.rstrip()
    if t.endswith(".") and not _SENT_END.search(t[:-1]):
        return t[:-1].rstrip()
    return text


def _recognize(wav: Path, duration: float, language: str | None) -> dict:
    with _lock:
        t0 = time.monotonic()
        kwargs = {"language": language} if language else {}
        if duration <= VAD_DIRECT_MAX_S:
            # Silence gate: silero VAD first. Pure silence/noise makes the
            # RNNT model hallucinate short canned phrases ("Okay.", "Bye"),
            # so if VAD finds no speech we return an empty transcript.
            speech = list(_state["vad"].segment(str(wav)))
            if not speech:
                processing = time.monotonic() - t0
                log.info("silence gate: no speech in %.2fs audio, skipping ASR", duration)
                return {
                    "text": "",
                    "segments": [],
                    "duration_s": round(duration, 2),
                    "processing_s": round(processing, 2),
                    "rtf": None,
                }
            text = _state["asr"].recognize(str(wav), **kwargs)
            segments = [Segment(start=0.0, end=round(duration, 2), text=text)] if text else []
        else:
            segments = []
            for seg in _state["vad_model"].recognize(str(wav), **kwargs):
                segments.append(
                    Segment(start=round(seg.start, 2), end=round(seg.end, 2), text=seg.text)
                )
            text = " ".join(s.text for s in segments).strip()
        text = _strip_final_dot(text)
        processing = time.monotonic() - t0
    rtf = round(duration / processing, 2) if processing > 0 and duration > 0 else None
    return {
        "text": text,
        "segments": segments,
        "duration_s": round(duration, 2),
        "processing_s": round(processing, 2),
        "rtf": rtf,
    }


def _check_auth(authorization: str | None) -> None:
    """Bearer-авторизация. Если GIGAAM_API_TOKEN не задан — запросы пропускаются (режим разработки)."""
    if not API_TOKEN:
        return
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(status_code=401, detail="missing Authorization: Bearer <token>")
    if not secrets.compare_digest(authorization[7:].strip(), API_TOKEN):
        raise HTTPException(status_code=401, detail="invalid token")


@app.get("/")
async def root() -> dict:
    return {"service": "gigaam-stt", "model": MODEL_ID, "quantization": QUANTIZATION,
            "usage": "POST /transcribe (multipart: file)"}


@app.get("/health")
async def health() -> dict:
    return {
        "status": "ok",
        "loaded": "asr" in _state,
        "model": MODEL_ID,
        "quantization": QUANTIZATION,
        "languages": list(_state.get("languages") or []),
        "threads": THREADS,
    }


async def _run_recognition(file: UploadFile, language: str | None) -> dict:
    data = await file.read()
    if not data:
        raise HTTPException(status_code=400, detail="empty file")
    if len(data) > MAX_UPLOAD_MB * 1024 * 1024:
        raise HTTPException(status_code=413, detail=f"file larger than {MAX_UPLOAD_MB} MB")

    suffix = Path(file.filename).suffix if file.filename else ""
    with tempfile.TemporaryDirectory(prefix="gigaam-") as td:
        td_path = Path(td)
        src = td_path / f"input{suffix}"
        src.write_bytes(data)
        wav = td_path / "audio.wav"
        try:
            await asyncio.to_thread(_convert_to_wav, src, wav)
            duration = await asyncio.to_thread(_wav_duration, wav)
        except AudioError as e:
            raise HTTPException(status_code=400, detail=f"audio conversion failed: {e}") from e
        except subprocess.TimeoutExpired as e:
            raise HTTPException(status_code=408, detail="audio conversion timed out") from e

        if duration <= 0:
            raise HTTPException(status_code=400, detail="audio has no duration")

        languages = _state.get("languages")
        if language and languages is not None and language not in languages:
            raise HTTPException(status_code=400, detail=f"language {language!r} not supported by model")

        try:
            return await asyncio.to_thread(_recognize, wav, duration, language)
        except Exception as e:  # noqa: BLE001
            log.exception("recognition failed")
            raise HTTPException(status_code=500, detail=f"recognition failed: {e}") from e


@app.post("/transcribe", response_model=TranscribeResponse)
async def transcribe(
    file: UploadFile = File(...),
    language: str | None = Query(None, description="Код языка для моделей с выбором языка (ru/en)"),
    authorization: str | None = Header(None),
) -> dict:
    _check_auth(authorization)
    return await _run_recognition(file, language)


@app.post("/v1/audio/transcriptions")
async def transcribe_openai(
    file: UploadFile = File(...),
    model: str | None = Form(None, description="Имя модели (игнорируется, используется фиксированная GigaAM)"),
    language: str | None = Form(None, description="Код языка (ru/en)"),
    response_format: str | None = Form(None, description="json (по умолчанию) или text"),
    temperature: str | None = Form(None),
    prompt: str | None = Form(None),
    authorization: str | None = Header(None),
):
    _check_auth(authorization)
    result = await _run_recognition(file, language)
    fmt = (response_format or "json").strip().lower()
    if fmt == "text":
        return PlainTextResponse(result["text"])
    return result


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host=HOST, port=PORT, log_level="info")