"""Provider-neutral live (full-duplex) voice + screen session interface.

A :class:`LiveSession` streams microphone PCM and screen JPEG frames up, and yields typed events down
(audio to play, text, tool calls, barge-in, end of turn). Provider adapters (Gemini Live, OpenAI
Realtime) only translate between this interface and their wire protocol.
"""

from __future__ import annotations

import asyncio
import json
from abc import ABC, abstractmethod
from dataclasses import dataclass, field
from typing import Any, AsyncIterator, Awaitable, Callable, Dict, List, Optional, Tuple, Union

LIVE_OUTPUT_SAMPLE_RATE = 24_000


class LiveSessionError(RuntimeError):
    """The live session could not be opened or broke while running."""


# ---------------------------------------------------------------------------------------------- events


@dataclass(frozen=True)
class AudioDelta:
    """A chunk of model speech: mono Int16 little-endian PCM."""

    pcm: bytes
    sample_rate: int = LIVE_OUTPUT_SAMPLE_RATE


@dataclass(frozen=True)
class TextDelta:
    text: str
    source: str = "model"  # model | output_transcript | input_transcript


@dataclass(frozen=True)
class ToolCall:
    call_id: str
    name: str
    args: Dict[str, Any] = field(default_factory=dict)


@dataclass(frozen=True)
class Interrupted:
    """The server detected the user talking over the model: drop any queued speech."""

    reason: str = "server_vad"


@dataclass(frozen=True)
class TurnComplete:
    reason: str = ""


@dataclass(frozen=True)
class LiveError:
    message: str
    fatal: bool = False


LiveEvent = Union[AudioDelta, TextDelta, ToolCall, Interrupted, TurnComplete, LiveError]


# ---------------------------------------------------------------------------------------------- tools


@dataclass(frozen=True)
class LiveTool:
    name: str
    description: str
    parameters: Dict[str, Any]


def _tool(name: str, description: str, prop: str, prop_doc: str) -> LiveTool:
    return LiveTool(
        name=name,
        description=description,
        parameters={
            "type": "object",
            "properties": {prop: {"type": "string", "description": prop_doc}},
            "required": [prop],
        },
    )


OXEARTH_LIVE_TOOLS: Tuple[LiveTool, ...] = (
    _tool("act", "Do something on the user's Mac or in their browser (open, click, type, scroll, navigate).",
          "instruction", "One clear goal or step, e.g. 'open Safari and search for the weather'."),
    _tool("find", "Look for something on the current screen and report where it is.",
          "query", "What to find, e.g. 'the Send button' or 'the unread email from Priya'."),
    _tool("check", "Verify on screen that something is now true after an action.",
          "expectation", "What should be visible, e.g. 'the weather results page is showing'."),
    _tool("say", "Speak a short update to the user while work continues.",
          "text", "One short sentence."),
)

DEFAULT_LIVE_INSTRUCTIONS = (
    "You are OxEarth, a calm voice companion that sees the user's screen and can control their Mac. "
    "Keep spoken replies to one or two short sentences. Use the act tool to do things, find to locate "
    "things, check to confirm results, and say for brief progress updates. Never claim something is done "
    "until check confirms it. Stop talking immediately when the user speaks."
)


# ------------------------------------------------------------------------------------------ interface


class LiveSession(ABC):
    name: str = "live"
    input_sample_rate: int = 16_000
    output_sample_rate: int = LIVE_OUTPUT_SAMPLE_RATE

    @abstractmethod
    async def connect(self) -> None: ...

    @abstractmethod
    async def send_audio_pcm(self, pcm: bytes) -> None:
        """Send mono Int16 PCM at ``input_sample_rate``."""

    @abstractmethod
    async def send_frame_jpeg(self, jpeg: bytes) -> None: ...

    @abstractmethod
    async def send_tool_result(self, call_id: str, result: Any, *, name: Optional[str] = None) -> None: ...

    @abstractmethod
    def receive_events(self) -> AsyncIterator[LiveEvent]: ...

    @abstractmethod
    async def close(self) -> None: ...

    async def interrupt(self) -> None:
        """Ask the server to stop the current response (local barge-in). Default: nothing to do."""
        return None

    async def __aenter__(self) -> "LiveSession":
        await self.connect()
        return self

    async def __aexit__(self, *exc: Any) -> None:
        await self.close()


# ----------------------------------------------------------------------------------- websocket helper

Connector = Callable[[str, Dict[str, str]], Awaitable[Any]]


async def default_connector(url: str, headers: Dict[str, str]) -> Any:
    try:
        from websockets.asyncio.client import connect
    except ImportError as exc:  # pragma: no cover - websockets is a core dependency
        raise LiveSessionError("The 'websockets' package is required for live sessions") from exc
    return await connect(url, additional_headers=headers, max_size=None, open_timeout=15)


class WSLiveSession(LiveSession):
    """Shared plumbing for JSON-over-WebSocket providers."""

    CONNECT_TIMEOUT_S = 15.0

    def __init__(self, *, connector: Optional[Connector] = None) -> None:
        self._connector = connector or default_connector
        self._ws: Any = None
        self._closed = False

    @property
    def connected(self) -> bool:
        return self._ws is not None and not self._closed

    async def _open(self, url: str, headers: Dict[str, str]) -> None:
        try:
            self._ws = await asyncio.wait_for(self._connector(url, headers), self.CONNECT_TIMEOUT_S)
        except LiveSessionError:
            raise
        except Exception as exc:
            # The URL can carry credentials, so only the exception type is reported.
            raise LiveSessionError(f"{self.name} live connection failed: {type(exc).__name__}") from exc
        self._closed = False

    async def _send_json(self, payload: Dict[str, Any]) -> None:
        if not self.connected:
            raise LiveSessionError(f"{self.name} live session is not connected")
        await self._ws.send(json.dumps(payload, separators=(",", ":")))

    async def _recv_json(self) -> Optional[Dict[str, Any]]:
        """Next JSON object, or ``None`` for a frame that is not a JSON object."""
        raw = await self._ws.recv()
        if isinstance(raw, (bytes, bytearray)):
            raw = bytes(raw).decode("utf-8", errors="replace")
        try:
            message = json.loads(raw)
        except (TypeError, ValueError):
            return None
        return message if isinstance(message, dict) else None

    @abstractmethod
    def _parse(self, message: Dict[str, Any]) -> List[LiveEvent]: ...

    async def receive_events(self) -> AsyncIterator[LiveEvent]:  # type: ignore[override]
        if self._ws is None:
            raise LiveSessionError(f"{self.name} live session is not connected")
        while not self._closed:
            try:
                message = await self._recv_json()
            except EOFError:
                return
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                if self._closed or type(exc).__name__ == "ConnectionClosedOK":
                    return
                raise LiveSessionError(f"{self.name} live connection lost: {type(exc).__name__}") from exc
            if message is None:
                continue
            for event in self._parse(message):
                yield event

    async def close(self) -> None:
        ws, self._ws = self._ws, None
        self._closed = True
        if ws is not None:
            try:
                await ws.close()
            except Exception:
                pass
