"""Gemini Live (``BidiGenerateContent``) adapter.

Audio in: 16 kHz mono Int16 PCM. Audio out: 24 kHz mono Int16 PCM. Screen frames go up as JPEG.
Barge-in arrives as ``serverContent.interrupted`` and is surfaced as :class:`Interrupted`.
"""

from __future__ import annotations

import asyncio
import base64
import os
import re
from typing import Any, Dict, List, Optional, Sequence

from .base import (
    DEFAULT_LIVE_INSTRUCTIONS,
    LIVE_OUTPUT_SAMPLE_RATE,
    OXEARTH_LIVE_TOOLS,
    AudioDelta,
    Connector,
    Interrupted,
    LiveEvent,
    LiveSessionError,
    LiveTool,
    TextDelta,
    ToolCall,
    TurnComplete,
    WSLiveSession,
)

GEMINI_LIVE_URL = (
    "wss://generativelanguage.googleapis.com/ws/"
    "google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
)
GEMINI_LIVE_MODEL = "models/gemini-2.5-flash-native-audio-preview-09-2025"
GEMINI_INPUT_RATE = 16_000
_RATE_RE = re.compile(r"rate=(\d+)")


class GeminiLiveSession(WSLiveSession):
    name = "gemini"
    input_sample_rate = GEMINI_INPUT_RATE
    output_sample_rate = LIVE_OUTPUT_SAMPLE_RATE

    def __init__(
        self,
        *,
        api_key: Optional[str] = None,
        model: Optional[str] = None,
        system_instruction: str = DEFAULT_LIVE_INSTRUCTIONS,
        tools: Sequence[LiveTool] = OXEARTH_LIVE_TOOLS,
        voice: Optional[str] = None,
        url: str = GEMINI_LIVE_URL,
        connector: Optional[Connector] = None,
    ) -> None:
        super().__init__(connector=connector)
        self._api_key = api_key or os.environ.get("GEMINI_API_KEY") or os.environ.get("GOOGLE_API_KEY") or ""
        model_name = model or os.environ.get("OXEARTH_GEMINI_LIVE_MODEL") or GEMINI_LIVE_MODEL
        self.model = model_name if model_name.startswith("models/") else f"models/{model_name}"
        self.system_instruction = system_instruction
        self.tools = tuple(tools)
        self.voice = voice
        self._url = url

    def __repr__(self) -> str:
        return f"GeminiLiveSession(model={self.model!r}, connected={self.connected})"

    # -- protocol --------------------------------------------------------------------------------

    def build_setup(self) -> Dict[str, Any]:
        generation: Dict[str, Any] = {"responseModalities": ["AUDIO"]}
        if self.voice:
            generation["speechConfig"] = {"voiceConfig": {"prebuiltVoiceConfig": {"voiceName": self.voice}}}
        setup: Dict[str, Any] = {
            "model": self.model,
            "generationConfig": generation,
            "systemInstruction": {"parts": [{"text": self.system_instruction}]},
            "tools": [
                {
                    "functionDeclarations": [
                        {"name": t.name, "description": t.description, "parameters": t.parameters}
                        for t in self.tools
                    ]
                }
            ],
            "realtimeInputConfig": {"automaticActivityDetection": {"disabled": False}},
            "inputAudioTranscription": {},
            "outputAudioTranscription": {},
        }
        return {"setup": setup}

    async def connect(self) -> None:
        if not self._api_key:
            raise LiveSessionError("Gemini Live needs GEMINI_API_KEY (or GOOGLE_API_KEY)")
        await self._open(self._url, {"x-goog-api-key": self._api_key})
        try:
            await self._send_json(self.build_setup())
            while True:
                message = await asyncio.wait_for(self._recv_json(), self.CONNECT_TIMEOUT_S)
                if message is None:
                    continue
                if "setupComplete" in message:
                    return
                if "error" in message:
                    raise LiveSessionError("Gemini Live rejected the session setup")
        except asyncio.TimeoutError as exc:
            await self.close()
            raise LiveSessionError("Gemini Live did not confirm the session in time") from exc
        except LiveSessionError:
            await self.close()
            raise
        except Exception as exc:
            await self.close()
            raise LiveSessionError(f"Gemini Live setup failed: {type(exc).__name__}") from exc

    async def send_audio_pcm(self, pcm: bytes) -> None:
        if not pcm:
            return
        await self._send_json(
            {
                "realtimeInput": {
                    "audio": {
                        "data": base64.b64encode(pcm).decode("ascii"),
                        "mimeType": f"audio/pcm;rate={self.input_sample_rate}",
                    }
                }
            }
        )

    async def send_frame_jpeg(self, jpeg: bytes) -> None:
        if not jpeg:
            return
        await self._send_json(
            {"realtimeInput": {"video": {"data": base64.b64encode(jpeg).decode("ascii"), "mimeType": "image/jpeg"}}}
        )

    async def send_tool_result(self, call_id: str, result: Any, *, name: Optional[str] = None) -> None:
        response = result if isinstance(result, dict) else {"result": result}
        await self._send_json(
            {"toolResponse": {"functionResponses": [{"id": call_id, "name": name or "", "response": response}]}}
        )

    # -- parsing ---------------------------------------------------------------------------------

    def _parse(self, message: Dict[str, Any]) -> List[LiveEvent]:
        events: List[LiveEvent] = []
        content = message.get("serverContent")
        if isinstance(content, dict):
            if content.get("interrupted"):
                events.append(Interrupted(reason="server_vad"))
            turn = content.get("modelTurn")
            parts = (turn.get("parts") or []) if isinstance(turn, dict) else []
            for part in parts:
                if not isinstance(part, dict):
                    continue
                inline = part.get("inlineData")
                if isinstance(inline, dict) and inline.get("data"):
                    match = _RATE_RE.search(str(inline.get("mimeType", "")))
                    rate = int(match.group(1)) if match else self.output_sample_rate
                    try:
                        events.append(AudioDelta(pcm=base64.b64decode(inline["data"]), sample_rate=rate))
                    except (ValueError, TypeError):
                        continue
                elif part.get("text"):
                    events.append(TextDelta(text=str(part["text"]), source="model"))
            for key, source in (("outputTranscription", "output_transcript"), ("inputTranscription", "input_transcript")):
                transcript = content.get(key)
                if isinstance(transcript, dict) and transcript.get("text"):
                    events.append(TextDelta(text=str(transcript["text"]), source=source))
            if content.get("turnComplete"):
                events.append(TurnComplete())
        tool_call = message.get("toolCall")
        if isinstance(tool_call, dict):
            for call in tool_call.get("functionCalls") or []:
                if isinstance(call, dict) and call.get("name"):
                    args = call.get("args")
                    events.append(
                        ToolCall(
                            call_id=str(call.get("id", "")),
                            name=str(call["name"]),
                            args=args if isinstance(args, dict) else {},
                        )
                    )
        return events
