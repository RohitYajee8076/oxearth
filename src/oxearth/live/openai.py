"""OpenAI Realtime adapter (WebSocket).

Audio in and out: 24 kHz mono Int16 PCM. The server's own VAD raises ``input_audio_buffer.speech_started``
when the user talks over the model; that is surfaced as :class:`Interrupted`.
"""

from __future__ import annotations

import base64
import json
import os
from typing import Any, Dict, List, Optional, Sequence
from urllib.parse import quote

from .base import (
    DEFAULT_LIVE_INSTRUCTIONS,
    OXEARTH_LIVE_TOOLS,
    AudioDelta,
    Connector,
    Interrupted,
    LiveError,
    LiveEvent,
    LiveSessionError,
    LiveTool,
    TextDelta,
    ToolCall,
    TurnComplete,
    WSLiveSession,
)

OPENAI_REALTIME_URL = "wss://api.openai.com/v1/realtime"
OPENAI_REALTIME_MODEL = "gpt-4o-realtime-preview"
OPENAI_PCM_RATE = 24_000

_AUDIO_DELTA = {"response.audio.delta", "response.output_audio.delta"}
_AUDIO_TRANSCRIPT_DELTA = {"response.audio_transcript.delta", "response.output_audio_transcript.delta"}
_TEXT_DELTA = {"response.text.delta", "response.output_text.delta"}
#: Errors that only say "nothing to cancel" after a local barge-in; they are not worth surfacing.
_BENIGN_ERROR_CODES = {"response_cancel_not_active", "item_truncate_invalid_item_id"}


class OpenAIRealtimeSession(WSLiveSession):
    name = "openai"
    input_sample_rate = OPENAI_PCM_RATE
    output_sample_rate = OPENAI_PCM_RATE

    def __init__(
        self,
        *,
        api_key: Optional[str] = None,
        model: Optional[str] = None,
        system_instruction: str = DEFAULT_LIVE_INSTRUCTIONS,
        tools: Sequence[LiveTool] = OXEARTH_LIVE_TOOLS,
        voice: str = "alloy",
        url: str = OPENAI_REALTIME_URL,
        connector: Optional[Connector] = None,
    ) -> None:
        super().__init__(connector=connector)
        self._api_key = api_key or os.environ.get("OPENAI_API_KEY") or ""
        self.model = model or os.environ.get("OXEARTH_OPENAI_REALTIME_MODEL") or OPENAI_REALTIME_MODEL
        self.system_instruction = system_instruction
        self.tools = tuple(tools)
        self.voice = voice
        self._url = url

    def __repr__(self) -> str:
        return f"OpenAIRealtimeSession(model={self.model!r}, connected={self.connected})"

    # -- protocol --------------------------------------------------------------------------------

    def build_session_update(self) -> Dict[str, Any]:
        return {
            "type": "session.update",
            "session": {
                "modalities": ["audio", "text"],
                "instructions": self.system_instruction,
                "voice": self.voice,
                "input_audio_format": "pcm16",
                "output_audio_format": "pcm16",
                "input_audio_transcription": {"model": "whisper-1"},
                "turn_detection": {"type": "server_vad", "create_response": True, "interrupt_response": True},
                "tools": [
                    {"type": "function", "name": t.name, "description": t.description, "parameters": t.parameters}
                    for t in self.tools
                ],
                "tool_choice": "auto",
            },
        }

    async def connect(self) -> None:
        if not self._api_key:
            raise LiveSessionError("OpenAI Realtime needs OPENAI_API_KEY")
        headers = {"Authorization": f"Bearer {self._api_key}", "OpenAI-Beta": "realtime=v1"}
        await self._open(f"{self._url}?model={quote(self.model, safe='')}", headers)
        await self._send_json(self.build_session_update())

    async def send_audio_pcm(self, pcm: bytes) -> None:
        if not pcm:
            return
        await self._send_json({"type": "input_audio_buffer.append", "audio": base64.b64encode(pcm).decode("ascii")})

    async def send_frame_jpeg(self, jpeg: bytes) -> None:
        if not jpeg:
            return
        data_url = "data:image/jpeg;base64," + base64.b64encode(jpeg).decode("ascii")
        await self._send_json(
            {
                "type": "conversation.item.create",
                "item": {"type": "message", "role": "user", "content": [{"type": "input_image", "image_url": data_url}]},
            }
        )

    async def send_tool_result(self, call_id: str, result: Any, *, name: Optional[str] = None) -> None:
        output = result if isinstance(result, str) else json.dumps(result, default=str)
        await self._send_json(
            {"type": "conversation.item.create", "item": {"type": "function_call_output", "call_id": call_id, "output": output}}
        )
        await self._send_json({"type": "response.create"})

    async def interrupt(self) -> None:
        if self.connected:
            await self._send_json({"type": "response.cancel"})

    # -- parsing ---------------------------------------------------------------------------------

    def _parse(self, message: Dict[str, Any]) -> List[LiveEvent]:
        kind = message.get("type")
        if kind in _AUDIO_DELTA and message.get("delta"):
            try:
                return [AudioDelta(pcm=base64.b64decode(message["delta"]), sample_rate=self.output_sample_rate)]
            except (ValueError, TypeError):
                return []
        if kind in _AUDIO_TRANSCRIPT_DELTA and message.get("delta"):
            return [TextDelta(text=str(message["delta"]), source="output_transcript")]
        if kind in _TEXT_DELTA and message.get("delta"):
            return [TextDelta(text=str(message["delta"]), source="model")]
        if kind == "conversation.item.input_audio_transcription.completed" and message.get("transcript"):
            return [TextDelta(text=str(message["transcript"]), source="input_transcript")]
        if kind == "input_audio_buffer.speech_started":
            return [Interrupted(reason="speech_started")]
        if kind == "response.function_call_arguments.done":
            try:
                args = json.loads(message.get("arguments") or "{}")
            except ValueError:
                args = {}
            return [ToolCall(call_id=str(message.get("call_id", "")), name=str(message.get("name", "")),
                             args=args if isinstance(args, dict) else {})]
        if kind == "response.done":
            return [TurnComplete(reason=str((message.get("response") or {}).get("status", "")))]
        if kind == "error":
            error = message.get("error") or {}
            if error.get("code") in _BENIGN_ERROR_CODES:
                return []
            return [LiveError(message=str(error.get("message", "OpenAI Realtime error")))]
        return []
