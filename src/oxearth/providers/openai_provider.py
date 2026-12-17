from __future__ import annotations

import re

from .base import ProviderDelta, ProviderRequest, text_content
from .compatible import CompatibleProvider


class OpenAIProvider(CompatibleProvider):
    @property
    def responses(self) -> bool:
        return self.config.openai_api == "responses"

    def request(self, system, user, image, max_tokens, *, stream, reasoning):
        if not self.responses:
            req = super().request(system, user, image, max_tokens, stream=stream, reasoning=reasoning)
            req.payload["max_completion_tokens"] = req.payload.pop("max_tokens")
            if re.match(r"^(?:o[1-9]|gpt-5)", self.config.model):
                req.payload.pop("temperature")
            return req
        content = [{"type": "input_text", "text": user}]
        if image and self.config.supports_vision:
            content.append({"type": "input_image", "image_url": f"data:image/jpeg;base64,{image}"})
        payload = {
            "model": self.config.model,
            "instructions": system,
            "input": [{"role": "user", "content": content}],
            "max_output_tokens": max_tokens,
            "stream": stream,
        }
        if reasoning:
            payload["reasoning"] = {"effort": self.config.reasoning_effort}
        return ProviderRequest(self.endpoint("responses"), self.bearer_headers(), payload)

    def response_text(self, data):
        if not self.responses:
            return super().response_text(data)
        if data.get("status") in {"failed", "incomplete"}:
            raise RuntimeError("OpenAI response did not complete.")
        return data.get("output_text") or "".join(
            text_content([part for part in item.get("content", []) if part.get("type") == "output_text"])
            for item in data.get("output", []) if item.get("type") == "message"
        )

    def deltas(self, event, request):
        if not self.responses:
            yield from super().deltas(event, request)
        elif event.get("type") == "response.output_text.delta":
            yield ProviderDelta(text=event.get("delta", ""))
        elif event.get("type") == "response.incomplete":
            reason = ((event.get("response") or {}).get("incomplete_details") or {}).get("reason")
            yield ProviderDelta(finish_reason=reason or "incomplete")
        elif event.get("type") == "response.completed":
            yield ProviderDelta(finish_reason="stop")
        elif event.get("type") == "response.failed":
            raise RuntimeError("OpenAI response failed.")
