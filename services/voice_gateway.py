import ctypes
import gc
import io
import os
import re
import resource
import threading
import time
import wave
from typing import Optional

import numpy as np
import sherpa_onnx
from fastapi import FastAPI, File, Form, HTTPException, UploadFile
from fastapi.responses import JSONResponse, Response
from pydantic import BaseModel

SV_DIR = "/opt/voice-gateway/models/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17"
KO_DIR = "/opt/voice-gateway/models/kokoro-multi-lang-v1_1"
IDLE_UNLOAD_SEC = 1800  # auto-free ~970MB RAM after 30 min idle

SPEAKER_MAP = {
    "af_maple": 0,
    "af_sol": 1,
    "bf_vale": 2,
    "zf_001": 3,
    "zf_002": 4,
    "zf_003": 5,
    "zf_004": 6,
    "zf_005": 7,
    "zf_008": 10,
    "zf_078": 45,
    "zm_009": 58,
    "zm_010": 59,
    "zm_014": 63,
    "zm_016": 65,
    "zm_041": 75,
    # Friendly aliases
    "alloy": 3,
    "nova": 4,
    "shimmer": 6,
    "onyx": 59,
    "echo": 63,
    "af_heart": 0,
}

CURATED_VOICES = [
    {"id": "zf_001", "label": "温柔女声 (zf_001)", "lang": "zh"},
    {"id": "zf_002", "label": "清亮女声 (zf_002)", "lang": "zh"},
    {"id": "zf_004", "label": "知性女声 (zf_004)", "lang": "zh"},
    {"id": "zf_008", "label": "甜美女声 (zf_008)", "lang": "zh"},
    {"id": "zm_009", "label": "温润男声 (zm_009)", "lang": "zh"},
    {"id": "zm_010", "label": "沉稳男声 (zm_010)", "lang": "zh"},
    {"id": "zm_014", "label": "磁性男声 (zm_014)", "lang": "zh"},
    {"id": "af_maple", "label": "English Female (af_maple)", "lang": "en"},
]

TAG_RE = re.compile(r"<\|[^|]+\|>")

app = FastAPI(title="Private Offline Voice Gateway", docs_url=None, redoc_url=None)

_asr_lock = threading.Lock()
_tts_lock = threading.Lock()
_asr: Optional[sherpa_onnx.OfflineRecognizer] = None
_tts: Optional[sherpa_onnx.OfflineTts] = None
_last_used = time.monotonic()


def _touch():
    global _last_used
    _last_used = time.monotonic()


def _get_asr() -> sherpa_onnx.OfflineRecognizer:
    global _asr
    if _asr is None:
        _asr = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            model=f"{SV_DIR}/model.int8.onnx",
            tokens=f"{SV_DIR}/tokens.txt",
            num_threads=4,
            use_itn=True,
            language="auto",
        )
    _touch()
    return _asr


def _get_tts() -> sherpa_onnx.OfflineTts:
    global _tts
    if _tts is None:
        cfg = sherpa_onnx.OfflineTtsConfig(
            model=sherpa_onnx.OfflineTtsModelConfig(
                kokoro=sherpa_onnx.OfflineTtsKokoroModelConfig(
                    model=f"{KO_DIR}/model.onnx",
                    voices=f"{KO_DIR}/voices.bin",
                    tokens=f"{KO_DIR}/tokens.txt",
                    data_dir=f"{KO_DIR}/espeak-ng-data",
                    dict_dir=f"{KO_DIR}/dict",
                    lexicon=f"{KO_DIR}/lexicon-us-en.txt,{KO_DIR}/lexicon-zh.txt",
                ),
                num_threads=4,
            ),
            rule_fsts=f"{KO_DIR}/phone-zh.fst,{KO_DIR}/date-zh.fst,{KO_DIR}/number-zh.fst",
            max_num_sentences=1,
        )
        _tts = sherpa_onnx.OfflineTts(cfg)
    _touch()
    return _tts


def _trim_libc_heap():
    try:
        ctypes.CDLL("libc.so.6").malloc_trim(0)
    except Exception:
        pass


def _current_rss_mb() -> float:
    try:
        with open("/proc/self/statm", "r", encoding="utf-8") as fh:
            rss_pages = int(fh.read().split()[1])
        return round(rss_pages * os.sysconf("SC_PAGE_SIZE") / (1024.0 * 1024.0), 1)
    except Exception:
        return round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024.0, 1)


def _idle_reaper():
    global _asr, _tts
    while True:
        time.sleep(60)
        if (_asr is not None or _tts is not None) and (time.monotonic() - _last_used > IDLE_UNLOAD_SEC):
            with _asr_lock:
                _asr = None
            with _tts_lock:
                _tts = None
            gc.collect()
            _trim_libc_heap()


threading.Thread(target=_idle_reaper, daemon=True).start()


def _decode_wav_to_16k_mono(raw: bytes) -> np.ndarray:
    with wave.open(io.BytesIO(raw), "rb") as wf:
        ch = wf.getnchannels()
        sr = wf.getframerate()
        sw = wf.getsampwidth()
        frames = wf.readframes(wf.getnframes())
    if sw == 2:
        samples = np.frombuffer(frames, dtype=np.int16).astype(np.float32) / 32768.0
    elif sw == 4:
        samples = np.frombuffer(frames, dtype=np.int32).astype(np.float32) / 2147483648.0
    else:
        raise ValueError(f"Unsupported sample width: {sw}")
    if ch > 1:
        samples = samples.reshape(-1, ch).mean(axis=1)
    if sr != 16000 and len(samples) > 1:
        new_len = int(round(len(samples) * 16000.0 / sr))
        idx = np.linspace(0, len(samples) - 1, new_len)
        samples = np.interp(idx, np.arange(len(samples)), samples).astype(np.float32)
    return np.ascontiguousarray(samples, dtype=np.float32)


def _encode_pcm16_wav(samples, sample_rate: int) -> bytes:
    arr = np.asarray(samples, dtype=np.float32)
    arr = np.clip(arr, -1.0, 1.0)
    pcm16 = (arr * 32767.0).astype(np.int16)
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm16.tobytes())
    return buf.getvalue()


class SpeechRequest(BaseModel):
    model: str = "kokoro-v1.1"
    input: str
    voice: str = "zf_001"
    speed: float = 1.05
    response_format: str = "wav"


@app.get("/v1/audio/health")
def health():
    return {
        "ok": True,
        "privacy": "100% local offline sherpa-onnx (zero third-party calls, zero transcript logging)",
        "asr_loaded": _asr is not None,
        "tts_loaded": _tts is not None,
        "rss_mb": _current_rss_mb(),
    }


@app.get("/v1/audio/voices")
def list_voices():
    return {"voices": CURATED_VOICES}


@app.post("/v1/audio/transcriptions")
async def transcribe(
    file: UploadFile = File(...),
    model: str = Form("sensevoice-small"),
    language: str = Form("auto"),
):
    raw = await file.read()
    if len(raw) < 44:
        raise HTTPException(status_code=400, detail="Audio file too short")
    try:
        samples = _decode_wav_to_16k_mono(raw)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"Invalid WAV audio: {exc}")
    if len(samples) < 800:
        return JSONResponse({"text": ""})

    with _asr_lock:
        asr = _get_asr()
        stream = asr.create_stream()
        stream.accept_waveform(16000, samples)
        asr.decode_stream(stream)
        text = TAG_RE.sub("", stream.result.text).strip()
    return JSONResponse({"text": text})


@app.post("/v1/audio/speech")
def synthesize(req: SpeechRequest):
    text = (req.input or "").strip()
    if not text:
        raise HTTPException(status_code=400, detail="Empty input text")
    text = text[:1200]
    voice_key = (req.voice or "zf_001").strip()
    if voice_key.isdigit():
        sid = max(0, min(102, int(voice_key)))
    else:
        sid = SPEAKER_MAP.get(voice_key, 3)
    speed = max(0.75, min(1.45, float(req.speed or 1.05)))

    with _tts_lock:
        tts = _get_tts()
        audio = tts.generate(text, sid=sid, speed=speed)
        wav_bytes = _encode_pcm16_wav(audio.samples, audio.sample_rate)
    return Response(content=wav_bytes, media_type="audio/wav")
