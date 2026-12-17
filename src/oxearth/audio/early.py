"""Speculative early transcription: start the STT while the speaker is merely pausing.

At ~350 ms of audio silence inside an open turn, a background task transcribes the audio heard so far.
If the speaker keeps talking, that work is cancelled and its result thrown away - it is *never*
submitted. If the turn endpoint arrives first, :meth:`SpeculativeEarlySTT.finalize` returns the
already-finished (or nearly finished) text, which hides most of the STT latency.
"""

from __future__ import annotations

import asyncio
import inspect
from collections import deque
from dataclasses import dataclass
from typing import Awaitable, Callable, Deque, Optional, Union

from .vad import PCM16_BYTES_PER_SAMPLE, TurnUpdate

Transcribe = Callable[[bytes], Union[str, Awaitable[str]]]


@dataclass
class SpeculativeStats:
    started: int = 0
    discarded: int = 0
    used: int = 0
    full_runs: int = 0


@dataclass(frozen=True)
class EarlyResult:
    text: str
    speculative: bool  # True when the text came from the early (pause-time) transcription


class SpeculativeEarlySTT:
    def __init__(
        self,
        transcribe: Transcribe,
        *,
        sample_rate: int = 16_000,
        start_after_s: float = 0.35,
        min_audio_s: float = 0.25,
        preroll_s: float = 0.3,
        on_ready: Optional[Callable[[str], None]] = None,
    ) -> None:
        self._transcribe = transcribe
        self.sample_rate = sample_rate
        self.start_after_s = start_after_s
        self.min_audio_s = min_audio_s
        self._preroll_limit = int(preroll_s * sample_rate) * PCM16_BYTES_PER_SAMPLE
        self._on_ready = on_ready
        self.stats = SpeculativeStats()
        self._preroll: Deque[bytes] = deque()
        self._preroll_bytes = 0
        self._active = False
        self._buf = bytearray()
        self._task: Optional["asyncio.Task[str]"] = None
        self._token = 0

    # -- state -----------------------------------------------------------------------------------

    @property
    def speculating(self) -> bool:
        return self._task is not None

    @property
    def active(self) -> bool:
        return self._active

    # -- feeding ---------------------------------------------------------------------------------

    def feed(self, pcm: bytes, update: TurnUpdate) -> None:
        """Offer one audio frame together with the endpointer's verdict for that frame."""
        if not self._active:
            if update.turn_started:
                self._active = True
                self._buf = bytearray(b"".join(self._preroll)) + bytearray(pcm)
                self._preroll.clear()
                self._preroll_bytes = 0
            else:
                self._remember_preroll(pcm)
                return
        else:
            self._buf += pcm

        if update.aborted:
            self.cancel()
            return
        if update.speech_resumed and self._task is not None:
            self._discard()
        if update.endpoint:
            return
        if (
            self._task is None
            and update.silence_s >= self.start_after_s
            and len(self._buf) >= self.min_audio_s * self.sample_rate * PCM16_BYTES_PER_SAMPLE
        ):
            self._start()

    def _remember_preroll(self, pcm: bytes) -> None:
        self._preroll.append(pcm)
        self._preroll_bytes += len(pcm)
        while self._preroll_bytes > self._preroll_limit and len(self._preroll) > 1:
            self._preroll_bytes -= len(self._preroll.popleft())

    # -- speculation -----------------------------------------------------------------------------

    def _start(self) -> None:
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return  # no event loop: simply skip the optimisation
        self._token += 1
        token = self._token
        audio = bytes(self._buf)
        self.stats.started += 1
        task = loop.create_task(self._run(audio))
        task.add_done_callback(lambda t, tok=token: self._finished(t, tok))
        self._task = task

    async def _run(self, audio: bytes) -> str:
        fn = self._transcribe
        if inspect.iscoroutinefunction(fn):
            result = await fn(audio)
        else:
            # Blocking engines (ONNX) must not stall the event loop; a cancelled thread's result is dropped.
            result = await asyncio.to_thread(fn, audio)
            if inspect.isawaitable(result):
                result = await result
        return str(result or "").strip()

    def _finished(self, task: "asyncio.Task[str]", token: int) -> None:
        if token != self._token or task.cancelled() or task.exception() is not None:
            return
        if self._on_ready is not None:
            self._on_ready(task.result())

    def _discard(self) -> None:
        """Speech resumed: cancel the early run and make sure its text can never be used."""
        task, self._task = self._task, None
        self._token += 1
        if task is not None:
            task.cancel()
            self.stats.discarded += 1

    def cancel(self) -> None:
        """Drop everything for the current turn (aborted turn, hard stop)."""
        self._discard()
        self._active = False
        self._buf = bytearray()

    # -- endpoint --------------------------------------------------------------------------------

    async def finalize(self) -> EarlyResult:
        """Called once the endpoint fired. Returns the best transcript for the whole turn."""
        task = self._task
        audio = bytes(self._buf)
        self._task = None
        self._token += 1
        self._active = False
        self._buf = bytearray()
        if task is not None:
            try:
                text = await task
            except asyncio.CancelledError:
                raise
            except Exception:
                text = None
            if text is not None:
                self.stats.used += 1
                return EarlyResult(text=text, speculative=True)
        if not audio:
            return EarlyResult(text="", speculative=False)
        self.stats.full_runs += 1
        return EarlyResult(text=await self._run(audio), speculative=False)
