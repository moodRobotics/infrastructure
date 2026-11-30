# !/usr/bin/env bash
# Para correr este script, asegúrate de tener permisos de superusuario (root) y hacerlo en el anfitrion del contenedor. Por ejemplo:
# sudo bash clusters/nvidia/qwen3-tts.sh

mkdir -p /srv/tts/qwen3-server /srv/tts/hf-cache /srv/tts/pip-cache

cat <<'EOF' > /srv/tts/qwen3-server/qwen3-tts.sh
#!/usr/bin/env bash
set -euo pipefail

export PYTHONUNBUFFERED=1
export PYTHONPATH="/app"
export HF_HOME="${HF_HOME:-/root/.cache/huggingface}"
export PIP_CACHE_DIR="${PIP_CACHE_DIR:-/root/.cache/pip}"
export QWEN_TTS_MODEL="${QWEN_TTS_MODEL:-Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice}"
export PORT="${PORT:-8000}"
export REQUIRE_GPU="${REQUIRE_GPU:-true}"

echo "[qwen3-tts] Instalando dependencias del sistema (sox, libsndfile1, ffmpeg, curl)..."
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
  git \
  sox \
  libsox-fmt-all \
  libsndfile1 \
  ffmpeg \
  curl

echo "[qwen3-tts] Verificando/instalando paquetes Python..."
pip install --no-cache-dir --root-user-action=ignore -U \
  qwen-tts \
  fastapi \
  uvicorn \
  soundfile

echo "[qwen3-tts] Verificando disponibilidad de GPU/CUDA..."
python3 - <<'PYCHECK'
import os, sys, torch
req_gpu = os.getenv("REQUIRE_GPU", "true").lower() in ("1", "true", "yes")
print("CUDA available:", torch.cuda.is_available())
if torch.cuda.is_available():
    print("Device count:", torch.cuda.device_count())
    print("Device 0:", torch.cuda.get_device_name(0))
elif req_gpu:
    print("ERROR: REQUIRE_GPU=true pero torch.cuda.is_available() es False", file=sys.stderr)
    sys.exit(1)
PYCHECK

if [ ! -f /app/server.py ]; then
  echo "[qwen3-tts] Creando /app/server.py por defecto..."
  cat <<'PYEOF' > /app/server.py
import io
import os
import torch
import soundfile as sf
from fastapi import FastAPI, HTTPException
from fastapi.responses import Response
from pydantic import BaseModel

app = FastAPI(title="Qwen3-TTS Local Server")

MODEL_ID = os.getenv("QWEN_TTS_MODEL", "Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice")
REQUIRE_GPU = os.getenv("REQUIRE_GPU", "true").lower() in ("1", "true", "yes")

if REQUIRE_GPU and not torch.cuda.is_available():
    raise RuntimeError("GPU requerida (REQUIRE_GPU=true) pero no hay CUDA disponible.")

DEVICE = "cuda:0" if torch.cuda.is_available() else "cpu"
DTYPE = torch.bfloat16 if torch.cuda.is_available() else torch.float32

model = None


class SpeechRequest(BaseModel):
    model: str | None = None
    input: str
    voice: str = "Vivian"
    language: str = "Spanish"
    instruct: str | None = None
    response_format: str = "wav"
    speed: float = 1.0


@app.on_event("startup")
def load_model():
    global model
    from qwen_tts import Qwen3TTSModel

    kwargs = {
        "device_map": DEVICE,
        "dtype": DTYPE,
    }
    if torch.cuda.is_available():
        kwargs["attn_implementation"] = "sdpa"

    model = Qwen3TTSModel.from_pretrained(MODEL_ID, **kwargs)

    try:
        model.generate_custom_voice(text="Listo.", language="Spanish", speaker="Vivian")
    except Exception:
        pass


@app.get("/health")
def health():
    gpu_name = torch.cuda.get_device_name(0) if torch.cuda.is_available() else None
    vram_alloc_mb = (
        round(torch.cuda.memory_allocated(0) / (1024 * 1024), 1)
        if torch.cuda.is_available()
        else 0.0
    )
    return {
        "status": "ok",
        "model": MODEL_ID,
        "device": DEVICE,
        "gpu_name": gpu_name,
        "vram_allocated_mb": vram_alloc_mb,
        "loaded": model is not None,
    }


@app.post("/v1/audio/speech")
def text_to_speech(req: SpeechRequest):
    if model is None:
        raise HTTPException(status_code=503, detail="Modelo aún cargando")
    if not req.input.strip():
        raise HTTPException(status_code=400, detail="El campo 'input' está vacío")

    kwargs = {
        "text": req.input,
        "language": req.language,
    }
    if req.voice:
        kwargs["speaker"] = req.voice
    if req.instruct:
        kwargs["instruct"] = req.instruct

    wavs, sr = model.generate_custom_voice(**kwargs)
    audio = wavs[0]
    if hasattr(audio, "detach"):
        audio = audio.detach().cpu().numpy()

    buf = io.BytesIO()
    sf.write(buf, audio, sr, format="WAV")
    buf.seek(0)
    return Response(content=buf.read(), media_type="audio/wav")
PYEOF
fi

echo "[qwen3-tts] Iniciando Uvicorn en 0.0.0.0:${PORT} con modelo ${QWEN_TTS_MODEL}..."
exec uvicorn server:app --host 0.0.0.0 --port "${PORT}"
EOF

chmod +x /srv/tts/qwen3-server/qwen3-tts.sh