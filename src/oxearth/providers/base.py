from __future__ import annotations

from abc import ABC, abstractmethod
from dataclasses import dataclass
import json
from typing import Any, AsyncIterator, Dict, Iterable, Optional, TYPE_CHECKING

if TYPE_CHECKING:
    import httpx
    from oxearth.llm import LLMConfig


@dataclass(frozen=True)
class ProviderRequest:
    url: str
    headers: Dict[str, str]
    payload: Dict[str, Any]


@dataclass(frozen=True)
class ProviderDelta:
    text: str = ""
    finish_reason: Optional[str] = None
    offset: Optional[int] = None


@dataclass(frozen=True)
class StreamEnd:
    finish_reason: Optional[str] = None

    @property
    def truncated(self) -> bool:
        return (self.finish_reason or "").lower() in {"length", "max_tokens", "max_output_tokens"}


class LLMProvider(ABC):
    def __init__(self, config: LLMConfig):
        self.config = config

    @abstractmethod
    def request(
        self, system: str, user: str, image: Optional[str], max_tokens: int,
        *, stream: bool, reasoning: bool,
    ) -> ProviderRequest:
        ...

    @abstractmethod
    def response_text(self, data: Dict[str, Any]) -> str:
        ...

    @abstractmethod
    def deltas(self, event: Dict[str, Any], request: ProviderRequest) -> Iterable[ProviderDelta]:
        ...

    def endpoint(self, suffix: str) -> str:
        url = self.config.base_url
        return url if url.endswith("/" + suffix) else f"{url}/{suffix}"

    def bearer_headers(self) -> Dict[str, str]:
        headers = {"Content-Type": "application/json"}
        if self.config.api_key:
            headers["Authorization"] = f"Bearer {self.config.api_key}"
        return headers


async def sse_events(response: httpx.Response) -> AsyncIterator[Dict[str, Any]]:
    data = []
    async for line in response.aiter_lines():
        if line.startswith("data:"):
            part = line[5:].lstrip(" ")
            if part == "[DONE]":
                break
            data.append(part)
            # Some compatible gateways omit the blank event separator.
            try:
                event = json.loads("\n".join(data))
            except json.JSONDecodeError:
                continue
            data.clear()
            if isinstance(event, dict):
                if event.get("type") == "error" or event.get("error"):
                    raise RuntimeError("LLM provider reported a streaming error.")
                yield event
        elif not line:
            data.clear()


def text_content(value: Any) -> str:
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        return "".join(
            item if isinstance(item, str) else str(item.get("text") or "")
            for item in value if isinstance(item, (str, dict))
        )
    return ""
