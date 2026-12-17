from __future__ import annotations

from typing import Any

from .base import LLMProvider, ProviderDelta, ProviderRequest, text_content


class AnthropicProvider(LLMProvider):
    def request(self, system, user, image, max_tokens, *, stream, reasoning):
        content: Any = user
        if image and self.config.supports_vision:
            content = [
                {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": image}},
                {"type": "text", "text": user},
            ]
        return ProviderRequest(self.endpoint("messages"), {
            "Content-Type": "application/json",
            "x-api-key": self.config.api_key,
            "anthropic-version": "2023-06-01",
        }, {
            "model": self.config.model, "system": system, "temperature": 0.0,
            "messages": [{"role": "user", "content": content}], "max_tokens": max_tokens, "stream": stream,
        })

    def response_text(self, data):
        return text_content([part for part in data["content"] if part.get("type") == "text"])

    def deltas(self, event, request):
        kind = event.get("type")
        if kind == "content_block_start":
            part = event.get("content_block") or {}
            if part.get("type") == "text":
                yield ProviderDelta(text=part.get("text", ""))
        elif kind == "content_block_delta":
            delta = event.get("delta") or {}
            if delta.get("type") == "text_delta":
                yield ProviderDelta(text=delta.get("text", ""))
        elif kind == "message_delta":
            yield ProviderDelta(finish_reason=(event.get("delta") or {}).get("stop_reason"))
