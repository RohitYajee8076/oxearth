from urllib.parse import urlsplit

from .anthropic_provider import AnthropicProvider
from .base import LLMProvider, StreamEnd
from .compatible import CompatibleProvider, discover_local_servers
from .gemini import GeminiProvider
from .openai_provider import OpenAIProvider

PROVIDERS = {
    "gemini": GeminiProvider,
    "openai": OpenAIProvider,
    "anthropic": AnthropicProvider,
    "compatible": CompatibleProvider,
}

_ALIASES = {
    "openai_compatible": "compatible", "litellm": "compatible", "ollama": "compatible",
    "lmstudio": "compatible", "vllm": "compatible", "openrouter": "compatible",
    "deepseek": "compatible", "vercel": "compatible", "vercel_ai_gateway": "compatible",
}


def resolve_provider(provider: str, base_url: str = "") -> str:
    name = provider.strip().lower().replace("-", "_")
    if name and name != "auto":
        name = _ALIASES.get(name, name)
        if name not in PROVIDERS:
            raise ValueError(f"Unsupported LLM_PROVIDER: {provider!r}")
        return name
    parsed = urlsplit(base_url)
    if parsed.hostname == "generativelanguage.googleapis.com" and "/openai" not in parsed.path:
        return "gemini"
    if parsed.hostname == "api.anthropic.com":
        return "anthropic"
    if parsed.hostname == "api.openai.com":
        return "openai"
    return "compatible"


__all__ = ["LLMProvider", "PROVIDERS", "StreamEnd", "discover_local_servers", "resolve_provider"]
