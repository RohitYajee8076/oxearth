"""Pluggable local, offline speech-to-text (optional ``onnx-asr`` runtime).

Nothing here imports ``onnx_asr`` at import time, so OxEarth works (and reports a clear status) when
the runtime is not installed. Models are pinned to exact Hugging Face commits and live under
``~/.oxearth/models/speech/<model>/``.
"""

from __future__ import annotations

import asyncio
import importlib
import importlib.util
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

DEFAULT_MODEL_KEY = "parakeet:v3"
RUNTIME_PACKAGE = "onnx-asr"
RUNTIME_EXTRAS = "onnx-asr[cpu,hub]"
INSTALL_HINT = f"pip install '{RUNTIME_EXTRAS}'"


class LocalSpeechError(RuntimeError):
    """Base class for local speech problems."""


class LocalSpeechUnavailable(LocalSpeechError):
    """The optional runtime (or one of its dependencies) is not installed."""


class UnknownSpeechModel(LocalSpeechError):
    """The requested model key is not in the registry."""


@dataclass(frozen=True)
class SpeechModelSpec:
    key: str  # registry key, e.g. "parakeet:v3"
    family: str  # parakeet | canary | whisper
    label: str
    onnx_asr_id: str  # name or Hugging Face repo id understood by onnx_asr.load_model
    hf_repo: str
    revision: str  # pinned commit
    quantization: Optional[str]
    languages: str
    license: str
    max_audio_s: Optional[float] = None  # hard input limit of the architecture (Whisper: 30 s)
    aliases: Tuple[str, ...] = ()
    notes: str = ""

    @property
    def slug(self) -> str:
        return re.sub(r"[^a-z0-9._-]+", "-", self.key.lower()).strip("-")


_BUILTIN_MODELS: Tuple[SpeechModelSpec, ...] = (
    SpeechModelSpec(
        key="parakeet:v3",
        family="parakeet",
        label="NVIDIA Parakeet TDT 0.6B v3",
        onnx_asr_id="nemo-parakeet-tdt-0.6b-v3",
        hf_repo="istupakov/parakeet-tdt-0.6b-v3-onnx",
        revision="12905fe4f1766394867ef901b8ef4673a1f4fe2b",
        quantization="int8",
        languages="25 European languages",
        license="CC-BY-4.0",
        aliases=("parakeet", "default"),
        notes="Default. Fast, accurate, punctuation + capitalization.",
    ),
    SpeechModelSpec(
        key="canary:180m-flash",
        family="canary",
        label="NVIDIA Canary 180M Flash",
        onnx_asr_id="istupakov/canary-180m-flash-onnx",
        hf_repo="istupakov/canary-180m-flash-onnx",
        revision="a5a8427ca53ed2a2f3e7ef61b7bb5fe9c77b50cb",
        quantization="int8",
        languages="English, French, German, Spanish",
        license="CC-BY-4.0",
        aliases=("canary",),
        notes="Smallest model; best on low-power Macs.",
    ),
    SpeechModelSpec(
        key="whisper:small",
        family="whisper",
        label="OpenAI Whisper Small",
        onnx_asr_id="onnx-community/whisper-small",
        hf_repo="onnx-community/whisper-small",
        revision="36050c46d777d46dc4b5f43f6d90574fc38f8732",
        quantization="int8",
        languages="99 languages",
        license="MIT",
        max_audio_s=30.0,
        aliases=("whisper",),
    ),
    SpeechModelSpec(
        key="whisper:turbo",
        family="whisper",
        label="OpenAI Whisper Large v3 Turbo",
        onnx_asr_id="onnx-community/whisper-large-v3-turbo",
        hf_repo="onnx-community/whisper-large-v3-turbo",
        revision="360ebcde2559d60bb474678be3c1de9ef347d01a",
        quantization="int8",
        languages="100 languages",
        license="MIT",
        max_audio_s=30.0,
        aliases=("turbo",),
    ),
)


def default_cache_root() -> Path:
    return Path.home() / ".oxearth" / "models" / "speech"


class SpeechModelRegistry:
    """Catalog of local speech models. Register extra specs to plug in more models."""

    def __init__(self, specs: Sequence[SpeechModelSpec] = _BUILTIN_MODELS, default_key: str = DEFAULT_MODEL_KEY) -> None:
        self._specs: Dict[str, SpeechModelSpec] = {}
        self._aliases: Dict[str, str] = {}
        self.default_key = default_key
        for spec in specs:
            self.register(spec)

    def register(self, spec: SpeechModelSpec) -> None:
        if not re.fullmatch(r"[a-z0-9][a-z0-9._:-]*", spec.key):
            raise ValueError(f"invalid model key: {spec.key!r}")
        self._specs[spec.key] = spec
        for alias in spec.aliases:
            self._aliases.setdefault(alias.lower(), spec.key)

    def list(self) -> List[SpeechModelSpec]:
        return list(self._specs.values())

    def resolve(self, key: Optional[str]) -> SpeechModelSpec:
        wanted = (key or self.default_key).strip().lower()
        wanted = self._aliases.get(wanted, wanted)
        spec = self._specs.get(wanted)
        if spec is None:
            known = ", ".join(sorted(self._specs))
            raise UnknownSpeechModel(f"Unknown local speech model {key!r}. Available: {known}")
        return spec


REGISTRY = SpeechModelRegistry()


def list_models() -> List[SpeechModelSpec]:
    return REGISTRY.list()


def resolve_model(key: Optional[str] = None) -> SpeechModelSpec:
    return REGISTRY.resolve(key)


def cache_dir(spec: SpeechModelSpec, cache_root: Optional[Path] = None) -> Path:
    """Model folder inside the cache root; refuses anything that would escape it."""
    root = (Path(cache_root) if cache_root is not None else default_cache_root()).expanduser().resolve()
    target = (root / spec.slug).resolve()
    if root != target and root not in target.parents:
        raise LocalSpeechError(f"unsafe cache path for model {spec.key!r}")
    return target


# ----------------------------------------------------------------------------------------- status


@dataclass(frozen=True)
class RuntimeStatus:
    installed: bool
    version: Optional[str] = None
    install_hint: str = INSTALL_HINT
    message: str = ""


@dataclass(frozen=True)
class ModelStatus:
    key: str
    runtime_installed: bool
    cached: bool
    cache_path: str
    ready: bool
    message: str


def runtime_status() -> RuntimeStatus:
    if importlib.util.find_spec("onnx_asr") is None:
        return RuntimeStatus(
            installed=False,
            message=f"onnx-asr is not installed. Install it with: {INSTALL_HINT}",
        )
    version: Optional[str] = None
    try:
        from importlib import metadata

        version = metadata.version(RUNTIME_PACKAGE)
    except Exception:
        version = None
    return RuntimeStatus(installed=True, version=version, message="onnx-asr runtime available")


def model_status(key: Optional[str] = None, cache_root: Optional[Path] = None) -> ModelStatus:
    spec = resolve_model(key)
    runtime = runtime_status()
    path = cache_dir(spec, cache_root)
    cached = path.is_dir() and any(path.rglob("*.onnx"))
    ready = runtime.installed and cached
    if not runtime.installed:
        message = runtime.message
    elif not cached:
        message = f"{spec.label} will be downloaded to {path} on first use (pinned {spec.revision[:8]})."
    else:
        message = f"{spec.label} is ready."
    return ModelStatus(spec.key, runtime.installed, cached, str(path), ready, message)


@dataclass(frozen=True)
class InstallResult:
    command: Tuple[str, ...]
    ran: bool
    returncode: Optional[int] = None
    output: str = ""


def install_command() -> Tuple[str, ...]:
    return (sys.executable, "-m", "pip", "install", RUNTIME_EXTRAS)


def install_runtime(*, run: bool = False, timeout_s: float = 900.0) -> InstallResult:
    """Return (and, only when ``run=True``, execute) the pip command that installs the runtime."""
    command = install_command()
    if not run:
        return InstallResult(command=command, ran=False)
    try:
        proc = subprocess.run(command, capture_output=True, text=True, timeout=timeout_s, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        return InstallResult(command=command, ran=True, returncode=-1, output=str(exc))
    return InstallResult(command=command, ran=True, returncode=proc.returncode, output=(proc.stdout + proc.stderr)[-4000:])


# ----------------------------------------------------------------------------------------- engine

Loader = Callable[..., Any]


def _to_waveform(pcm: bytes) -> Any:
    usable = pcm[: len(pcm) - (len(pcm) % 2)]
    try:
        import numpy as np  # onnx-asr depends on numpy, so it is present whenever the runtime is
    except ImportError:
        import array

        samples = array.array("h")
        samples.frombytes(usable)
        return array.array("f", (s / 32768.0 for s in samples))
    return np.frombuffer(usable, dtype="<i2").astype(np.float32) / 32768.0


class LocalSpeechEngine:
    """Lazy-loading offline transcriber. Safe to construct without ``onnx-asr`` installed."""

    def __init__(
        self,
        model_key: Optional[str] = None,
        *,
        cache_root: Optional[Path] = None,
        registry: Optional[SpeechModelRegistry] = None,
        loader: Optional[Loader] = None,
        providers: Optional[Sequence[str]] = None,
    ) -> None:
        self.spec = (registry or REGISTRY).resolve(model_key)
        self.cache_root = cache_root
        self._loader = loader
        self._providers = list(providers) if providers else None
        self._model: Any = None

    @property
    def loaded(self) -> bool:
        return self._model is not None

    @property
    def available(self) -> bool:
        return self._loader is not None or runtime_status().installed

    def status(self) -> ModelStatus:
        return model_status(self.spec.key, self.cache_root)

    def load(self) -> None:
        if self._model is not None:
            return
        loader = self._loader
        if loader is None:
            if not runtime_status().installed:
                raise LocalSpeechUnavailable(
                    f"Local speech needs the optional onnx-asr runtime. Install it with: {INSTALL_HINT}"
                )
            try:
                loader = importlib.import_module("onnx_asr").load_model
            except Exception as exc:
                raise LocalSpeechUnavailable(f"onnx-asr could not be imported ({exc}). Try: {INSTALL_HINT}") from exc
        target = cache_dir(self.spec, self.cache_root)
        target.mkdir(parents=True, exist_ok=True)
        kwargs: Dict[str, Any] = {"path": target, "revision": self.spec.revision}
        if self.spec.quantization:
            kwargs["quantization"] = self.spec.quantization
        if self._providers:
            kwargs["providers"] = self._providers
        try:
            self._model = loader(self.spec.onnx_asr_id, **kwargs)
        except ImportError as exc:
            raise LocalSpeechUnavailable(f"A dependency of onnx-asr is missing ({exc}). Try: {INSTALL_HINT}") from exc
        except Exception as exc:
            raise LocalSpeechError(f"Could not load {self.spec.label}: {exc}") from exc

    def transcribe_pcm16(self, pcm: bytes, sample_rate: int = 16_000, language: Optional[str] = None) -> str:
        if sample_rate != 16_000:
            raise LocalSpeechError("local speech models expect 16 kHz mono Int16 PCM")
        if len(pcm) < 2:
            return ""
        self.load()
        limit = self.spec.max_audio_s
        window = int(limit * sample_rate) * 2 if limit else len(pcm)
        parts = [self._recognize(pcm[i : i + window], language) for i in range(0, len(pcm), window)]
        return " ".join(p for p in parts if p).strip()

    def _recognize(self, pcm: bytes, language: Optional[str]) -> str:
        waveform = _to_waveform(pcm)
        kwargs: Dict[str, Any] = {"sample_rate": 16_000}
        if language:
            kwargs["language"] = language
        try:
            result = self._model.recognize(waveform, **kwargs)
        except TypeError:
            result = self._model.recognize(waveform)
        except Exception as exc:
            raise LocalSpeechError(f"Local transcription failed: {exc}") from exc
        return str(getattr(result, "text", result) or "").strip()

    async def atranscribe_pcm16(self, pcm: bytes, sample_rate: int = 16_000, language: Optional[str] = None) -> str:
        return await asyncio.to_thread(self.transcribe_pcm16, pcm, sample_rate, language)
