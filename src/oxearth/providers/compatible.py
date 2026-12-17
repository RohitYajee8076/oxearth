from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from typing import Any, Dict, Iterable, List, Optional

import httpx

from .base import LLMProvider, ProviderDelta, ProviderRequest, text_content


class CompatibleProvider(LLMProvider):
    def request(self, system, user, image, max_tokens, *, stream, reasoning):
        content: Any = user
        if image and self.config.supports_vision:
            content = [
                {"type": "text", "text": user},
                {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{image}"}},
            ]
        payload = {
            "model": self.config.model,
            "temperature": 0.0,
            "max_tokens": max_tokens,
            "stream": stream,
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": content},
            ],
        }
        if reasoning:
            payload["reasoning_effort"] = self.config.reasoning_effort
        return ProviderRequest(self.endpoint("chat/completions"), self.bearer_headers(), payload)

    def response_text(self, data):
        return text_content(data["choices"][0]["message"]["content"])

    def deltas(self, event, request) -> Iterable[ProviderDelta]:
        choices = event.get("choices") or []
        if choices:
            choice = choices[0]
            delta = choice.get("delta") or {}
            offset = event.get("offset", delta.get("offset"))
            yield ProviderDelta(
                text_content(delta.get("content")), choice.get("finish_reason"),
                offset if type(offset) is int else None,
            )


_LOCAL_ENDPOINTS = {
    "ollama": "http://127.0.0.1:11434/v1",
    "lmstudio": "http://127.0.0.1:1234/v1",
    "vllm": "http://127.0.0.1:8000/v1",
}
_NAMED_GATEWAYS = {
    "deepseek": ("https://api.deepseek.com/v1", "deepseek-chat", "DEEPSEEK_API_KEY"),
    "openrouter": ("https://openrouter.ai/api/v1", "openai/gpt-4o-mini", "OPENROUTER_API_KEY"),
    "vercel": ("https://ai-gateway.vercel.sh/v1", "openai/gpt-4o-mini", "AI_GATEWAY_API_KEY"),
}


def compatible_defaults(name: str):
    name = name.strip().lower().replace("-", "_")
    if name in _LOCAL_ENDPOINTS:
        return _LOCAL_ENDPOINTS[name], "", ""
    return _NAMED_GATEWAYS.get("vercel" if name == "vercel_ai_gateway" else name)


def discover_local_servers(timeout_s: float = 0.4) -> List[Dict[str, Any]]:
    """Probe only the three known loopback model-list endpoints, without credentials or proxies."""
    def probe(item) -> Optional[Dict[str, Any]]:
        name, url = item
        try:
            with httpx.Client(timeout=timeout_s, trust_env=False) as client:
                response = client.get(f"{url}/models")
                if response.status_code != 200:
                    return None
                data = response.json().get("data")
                if not isinstance(data, list):
                    return None
                models = [entry["id"] for entry in data if isinstance(entry, dict) and isinstance(entry.get("id"), str)]
                return {"name": name, "base_url": url, "models": models}
        except (httpx.HTTPError, ValueError, AttributeError):
            return None

    with ThreadPoolExecutor(max_workers=len(_LOCAL_ENDPOINTS)) as pool:
        return [result for result in pool.map(probe, _LOCAL_ENDPOINTS.items()) if result is not None]
