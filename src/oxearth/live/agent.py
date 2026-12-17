"""DuplexLiveAgent: live audio + screen streaming with local barge-in and tool dispatch.

The agent owns the glue around a :class:`~oxearth.live.base.LiveSession`:

* microphone PCM goes through a local :class:`~oxearth.audio.vad.EnergyVAD`; the moment real speech
  starts while the model is talking, queued speech is flushed and the host player is told to stop
  (no round trip to the server needed);
* stale audio that is still in flight after a local barge-in is dropped until the server confirms the cut;
* screen frames are rate limited and de-duplicated;
* tool calls (``act`` / ``find`` / ``check`` / ``say``) run in their own tasks and are answered back;
* ``close()`` tears everything down and is safe to call twice.
"""

from __future__ import annotations

import asyncio
import hashlib
import inspect
import time
from collections import deque
from dataclasses import dataclass
from typing import Any, Awaitable, Callable, Deque, Optional, Set, Union

from ..audio.vad import EnergyVAD, LinearResampler, VADConfig, VADEvent
from .base import (
    AudioDelta,
    Interrupted,
    LiveError,
    LiveSession,
    LiveSessionError,
    TextDelta,
    ToolCall,
    TurnComplete,
)

ToolHandler = Callable[[ToolCall], Union[Any, Awaitable[Any]]]


@dataclass
class AgentStats:
    barge_ins: int = 0
    server_interrupts: int = 0
    flushed_chunks: int = 0
    dropped_stale_audio: int = 0
    frames_sent: int = 0
    frames_skipped: int = 0
    tool_calls: int = 0
    tool_errors: int = 0


class DuplexLiveAgent:
    def __init__(
        self,
        session: LiveSession,
        *,
        on_tool_call: ToolHandler,
        on_audio: Optional[Callable[[AudioDelta], None]] = None,
        on_flush: Optional[Callable[[], None]] = None,
        on_text: Optional[Callable[[TextDelta], None]] = None,
        on_turn_complete: Optional[Callable[[TurnComplete], None]] = None,
        on_error: Optional[Callable[[str], None]] = None,
        vad: Optional[EnergyVAD] = None,
        barge_in_enabled: bool = True,
        echo_guard_db: float = 8.0,
        frame_min_interval_s: float = 0.5,
        input_sample_rate: Optional[int] = None,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self.session = session
        self._on_tool_call = on_tool_call
        self._on_audio = on_audio
        self._on_flush = on_flush
        self._on_text = on_text
        self._on_turn_complete = on_turn_complete
        self._on_error = on_error
        self.vad = vad or EnergyVAD(VADConfig(sample_rate=session.input_sample_rate))
        self.barge_in_enabled = barge_in_enabled
        self.echo_guard_db = echo_guard_db
        self.frame_min_interval_s = frame_min_interval_s
        self.input_sample_rate = input_sample_rate or session.input_sample_rate
        self._clock = clock
        self._resampler: Optional[LinearResampler] = None
        if self.input_sample_rate != self.vad.config.sample_rate:
            self._resampler = LinearResampler(self.input_sample_rate, self.vad.config.sample_rate)
        self._session_resampler: Optional[LinearResampler] = None
        if self.vad.config.sample_rate != session.input_sample_rate:
            self._session_resampler = LinearResampler(self.vad.config.sample_rate, session.input_sample_rate)

        self.generation = 0
        self.stats = AgentStats()
        self.error: Optional[str] = None
        self._playback: Deque[AudioDelta] = deque()
        self._playout_end = 0.0
        self._muted = False
        self._closed = False
        self._pump_task: Optional["asyncio.Task[None]"] = None
        self._tool_tasks: Set["asyncio.Task[None]"] = set()
        self._last_frame_at: Optional[float] = None
        self._last_frame_hash: Optional[bytes] = None

    # -- lifecycle -------------------------------------------------------------------------------

    async def start(self) -> None:
        if self._pump_task is not None:
            return
        await self.session.connect()
        self._closed = False
        self._pump_task = asyncio.get_running_loop().create_task(self._pump())

    async def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        tasks = [t for t in (self._pump_task, *self._tool_tasks) if t is not None and t is not asyncio.current_task()]
        for task in tasks:
            task.cancel()
        self._pump_task = None
        self._playback.clear()
        self._playout_end = 0.0
        try:
            await self.session.close()
        finally:
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)
            self._tool_tasks.clear()

    async def __aenter__(self) -> "DuplexLiveAgent":
        await self.start()
        return self

    async def __aexit__(self, *exc: Any) -> None:
        await self.close()

    # -- model speech state ----------------------------------------------------------------------

    @property
    def model_speaking(self) -> bool:
        return bool(self._playback) or self._clock() < self._playout_end

    @property
    def playback_depth(self) -> int:
        return len(self._playback)

    def pull_playback(self) -> Optional[AudioDelta]:
        """Next queued model audio chunk for pull-style hosts (``None`` when empty)."""
        return self._playback.popleft() if self._playback else None

    # -- upstream: microphone --------------------------------------------------------------------

    async def feed_audio(self, pcm: bytes) -> None:
        """Feed mono Int16 mic PCM (at ``input_sample_rate``). Runs local VAD, then forwards upstream."""
        if self._closed or not pcm:
            return
        vad_pcm = self._resampler.process(pcm) if self._resampler else pcm
        guard = self.echo_guard_db if self.model_speaking else 0.0
        frame = self.vad.process(vad_pcm, guard_db=guard)
        if frame.event == VADEvent.SPEECH_START and self.barge_in_enabled and self.model_speaking:
            await self.barge_in("local_vad")
        elif frame.ended:
            self._muted = False
        upstream = self._session_resampler.process(vad_pcm) if self._session_resampler else vad_pcm
        await self.session.send_audio_pcm(upstream)

    async def send_frame(self, jpeg: bytes) -> bool:
        """Send a screen frame unless it is too soon after the last one or identical to it."""
        if self._closed or not jpeg:
            return False
        now = self._clock()
        digest = hashlib.blake2b(jpeg, digest_size=8).digest()
        too_soon = self._last_frame_at is not None and now - self._last_frame_at < self.frame_min_interval_s
        if too_soon or digest == self._last_frame_hash:
            self.stats.frames_skipped += 1
            return False
        self._last_frame_at = now
        self._last_frame_hash = digest
        await self.session.send_frame_jpeg(jpeg)
        self.stats.frames_sent += 1
        return True

    # -- barge-in --------------------------------------------------------------------------------

    def _flush_local(self) -> int:
        flushed = len(self._playback)
        self._playback.clear()
        self._playout_end = 0.0
        self.generation += 1
        self.stats.flushed_chunks += flushed
        if self._on_flush is not None:
            self._on_flush()
        return flushed

    async def barge_in(self, reason: str = "manual") -> int:
        """Stop the model's speech now. Local flush first, then tell the server. Returns chunks flushed."""
        flushed = self._flush_local()
        self._muted = True
        self.stats.barge_ins += 1
        try:
            await self.session.interrupt()
        except LiveSessionError as exc:
            self._report(str(exc))
        return flushed

    # -- downstream: server events ---------------------------------------------------------------

    async def _pump(self) -> None:
        try:
            async for event in self.session.receive_events():
                self._handle(event)
        except asyncio.CancelledError:
            raise
        except LiveSessionError as exc:
            if not self._closed:
                self.error = str(exc)
                self._report(str(exc))

    def _handle(self, event: Any) -> None:
        if isinstance(event, AudioDelta):
            if self._muted:
                self.stats.dropped_stale_audio += 1
                return
            now = self._clock()
            duration = len(event.pcm) / 2 / float(event.sample_rate or 1)
            self._playout_end = max(now, self._playout_end) + duration
            self._playback.append(event)
            if self._on_audio is not None:
                self._on_audio(event)
        elif isinstance(event, Interrupted):
            self.stats.server_interrupts += 1
            if not self._muted:  # a local barge-in already flushed
                self._flush_local()
            self._muted = False  # the server has cut the old response; new audio is a new response
        elif isinstance(event, TextDelta):
            if self._on_text is not None:
                self._on_text(event)
        elif isinstance(event, ToolCall):
            task = asyncio.get_running_loop().create_task(self._run_tool(event))
            self._tool_tasks.add(task)
            task.add_done_callback(self._tool_tasks.discard)
        elif isinstance(event, TurnComplete):
            self._muted = False
            if self._on_turn_complete is not None:
                self._on_turn_complete(event)
        elif isinstance(event, LiveError):
            self._report(event.message)

    async def _run_tool(self, call: ToolCall) -> None:
        self.stats.tool_calls += 1
        try:
            result = self._on_tool_call(call)
            if inspect.isawaitable(result):
                result = await result
            payload: Any = {"ok": True} if result is None else result
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            self.stats.tool_errors += 1
            payload = {"error": f"{type(exc).__name__}: {exc}"}
        if self._closed:
            return
        try:
            await self.session.send_tool_result(call.call_id, payload, name=call.name)
        except LiveSessionError as exc:
            self._report(str(exc))

    def _report(self, message: str) -> None:
        if self._on_error is not None:
            self._on_error(message)
