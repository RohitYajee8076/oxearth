"""Unified speech-to-text front door: local ONNX, loopback Whisper server, or cloud OpenAI-compatible.

Privacy rules (enforced here, not left to callers):

* ``voice_stays_local`` (default **True**) means audio may only go to a loopback host. Any other URL
  is rejected with :class:`VoiceLocalityError` before a single byte is sent.
* The loopback Whisper backend only talks to ``127.0.0.1`` / ``localhost`` / ``::1`` unless BOTH
  ``voice_stays_local=False`` and ``allow_non_loopback_whisper=True`` are set explicitly.
* Redirects are never followed, so a loopback server cannot bounce audio to another host.
"""

from __future__ import annotations

import io
import os
import wave
from dataclasses import dataclass, field, replace
from enum import Enum
from typing import Any, Optional
from urllib.parse import urlsplit

from .local_speech import DEFAULT_MODEL_KEY, LocalSpeechEngine

LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})
DEFAULT_LOOPBACK_WHISPER_URL = "http://127.0.0.1:8080"
DEFAULT_CLOUD_URL = "https://api.openai.com/v1"
DEFAULT_CLOUD_MODEL = "gpt-4o-mini-transcribe"
MIN_AUDIO_S = 0.1


class STTBackend(str, Enum):
    LOCAL_ONNX = "local_onnx"
    LOOPBACK_WHISPER = "loopback_whisper"
    CLOUD_OPENAI = "cloud_openai"


class STTConfigError(ValueError):
    """The STT configuration is invalid."""


class VoiceLocalityError(STTConfigError):
    """The configuration would send voice somewhere the user did not allow."""


class STTRequestError(RuntimeError):
    """The transcription server answered with an error or an unreadable body."""


def is_loopback_url(url: str) -> bool:
    """True only for http(s) URLs whose host is exactly 127.0.0.1, localhost or ::1."""
    try:
        parts = urlsplit(url.strip())
        host = parts.hostname
    except ValueError:
        return False
    return parts.scheme in ("http", "https") and host is not None and host.lower() in LOOPBACK_HOSTS


def pcm_to_wav(pcm: bytes, sample_rate: int = 16_000) -> bytes:
    """Wrap mono Int16 PCM in a WAV container."""
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav:
        wav.setnchannels(1)
        wav.setsampwidth(2)
        wav.setframerate(sample_rate)
        wav.writeframes(pcm[: len(pcm) - (len(pcm) % 2)])
    return buf.getvalue()


def _env_bool(name: str, default: bool) -> bool:
    raw = os.environ.get(name)
    if raw is None:
        return default
    return raw.strip().lower() in ("1", "true", "yes", "on")


@dataclass(frozen=True)
class STTConfig:
    backend: STTBackend = STTBackend.LOCAL_ONNX
    model: Optional[str] = None  # local registry key, or the model name sent to the HTTP server
    base_url: Optional[str] = None
    api_key: Optional[str] = field(default=None, repr=False)
    language: Optional[str] = None
    voice_stays_local: bool = True
    allow_non_loopback_whisper: bool = False
    endpoint_path: Optional[str] = None
    timeout_s: float = 30.0

    @classmethod
    def from_env(cls) -> "STTConfig":
        backend = STTBackend(os.environ.get("OXEARTH_STT_BACKEND", STTBackend.LOCAL_ONNX.value))
        return cls(
            backend=backend,
            model=os.environ.get("OXEARTH_STT_MODEL") or None,
            base_url=os.environ.get("OXEARTH_STT_URL") or None,
            api_key=os.environ.get("OXEARTH_STT_API_KEY") or os.environ.get("OPENAI_API_KEY") or None,
            language=os.environ.get("OXEARTH_STT_LANGUAGE") or None,
            voice_stays_local=_env_bool("OXEARTH_VOICE_STAYS_LOCAL", True),
        )

    @property
    def resolved_url(self) -> Optional[str]:
        if self.backend is STTBackend.LOCAL_ONNX:
            return None
        if self.backend is STTBackend.LOOPBACK_WHISPER:
            base = self.base_url or DEFAULT_LOOPBACK_WHISPER_URL
            path = self.endpoint_path or "/inference"
        else:
            base = self.base_url or DEFAULT_CLOUD_URL
            path = self.endpoint_path or "/audio/transcriptions"
        return base.rstrip("/") + "/" + path.lstrip("/")

    def validate(self) -> "STTConfig":
        url = self.resolved_url
        if url is None:
            return self
        parts = urlsplit(url)
        if parts.scheme not in ("http", "https") or not parts.hostname:
            raise STTConfigError(f"STT url must be http(s) with a host: {url!r}")
        loopback = is_loopback_url(url)
        if self.voice_stays_local and not loopback:
            raise VoiceLocalityError(
                "voice_stays_local is on, so speech may only go to 127.0.0.1, localhost or ::1. "
                "Use the local ONNX backend, or turn voice_stays_local off to use a remote server."
            )
        if self.backend is STTBackend.LOOPBACK_WHISPER and not loopback and not self.allow_non_loopback_whisper:
            raise VoiceLocalityError(
                "The Whisper server must be on loopback (127.0.0.1, localhost or ::1). "
                "Set allow_non_loopback_whisper=True (and voice_stays_local=False) to override."
            )
        if not loopback and parts.scheme != "https":
            raise STTConfigError("Remote speech servers must use https")
        if self.backend is STTBackend.CLOUD_OPENAI and not loopback and not self.api_key:
            raise STTConfigError("The cloud transcription backend needs an API key")
        return self


class SpeechTranscriber:
    """One ``transcribe`` call for every backend."""

    def __init__(
        self,
        config: Optional[STTConfig] = None,
        *,
        local_engine: Optional[LocalSpeechEngine] = None,
        transport: Any = None,
    ) -> None:
        self.config = (config or STTConfig()).validate()
        self._engine = local_engine
        self._transport = transport  # httpx transport override (tests)
        self._client: Any = None

    def with_config(self, **changes: Any) -> "SpeechTranscriber":
        return SpeechTranscriber(replace(self.config, **changes), local_engine=self._engine, transport=self._transport)

    async def transcribe(self, pcm: bytes, sample_rate: int = 16_000) -> str:
        if len(pcm) / 2 / float(sample_rate) < MIN_AUDIO_S:
            return ""
        if self.config.backend is STTBackend.LOCAL_ONNX:
            return await self._local().atranscribe_pcm16(pcm, sample_rate, self.config.language)
        return await self._http(pcm, sample_rate)

    def _local(self) -> LocalSpeechEngine:
        if self._engine is None:
            self._engine = LocalSpeechEngine(self.config.model or DEFAULT_MODEL_KEY)
        return self._engine

    async def _http(self, pcm: bytes, sample_rate: int) -> str:
        import httpx

        cfg = self.config.validate()  # re-check right before audio leaves the process
        url = cfg.resolved_url or ""
        data = {"response_format": "json", "temperature": "0"}
        if cfg.backend is STTBackend.CLOUD_OPENAI or cfg.model:
            data["model"] = cfg.model or DEFAULT_CLOUD_MODEL
        if cfg.language:
            data["language"] = cfg.language
        headers = {"Authorization": f"Bearer {cfg.api_key}"} if cfg.api_key else {}
        files = {"file": ("speech.wav", pcm_to_wav(pcm, sample_rate), "audio/wav")}
        if self._client is None:
            self._client = httpx.AsyncClient(
                timeout=cfg.timeout_s, follow_redirects=False, transport=self._transport
            )
        try:
            response = await self._client.post(url, data=data, files=files, headers=headers)
        except httpx.HTTPError as exc:
            raise STTRequestError(f"Speech server unreachable: {type(exc).__name__}") from exc
        if response.status_code != 200:
            raise STTRequestError(f"Speech server returned HTTP {response.status_code}")
        try:
            payload = response.json()
        except ValueError as exc:
            raise STTRequestError("Speech server returned a non-JSON body") from exc
        if not isinstance(payload, dict):
            raise STTRequestError("Speech server returned an unexpected JSON shape")
        return str(payload.get("text", "")).strip()

    async def aclose(self) -> None:
        if self._client is not None:
            await self._client.aclose()
            self._client = None

    async def __aenter__(self) -> "SpeechTranscriber":
        return self

    async def __aexit__(self, *exc: Any) -> None:
        await self.aclose()
