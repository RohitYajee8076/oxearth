from __future__ import annotations

import base64
import json
import os
import re
from typing import Any, Iterable, List, Set, Tuple
from urllib.parse import quote


_SECRET_FIELD_NAMES = frozenset({
    "access_token", "api_key", "apikey", "authorization", "proxy-authorization", "sig", "token", "x-api-key",
})
_PROXY_USERINFO = re.compile(r"(?i)\b((?:https?|socks5h?)://)[^/\s?#\"'\\]+@")
_QUERY_SECRET = re.compile(
    r"(?i)([?&](?:amp;)?(?:api[_-]?key|access_token|token|sig)=)[^&#\s\"'<>\\]*"
)
_CREDENTIAL_HEADER = re.compile(
    r"""(?ix)(\b(?:x-api-key|(?:proxy-)?authorization)["']?\s*[:=]\s*)
    (?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|(?:(?:bearer|basic|token)[ \t]+)?
    (?:\[REDACTED\]|[^\s"',;}\]]+))"""
)

# Defense-in-depth patterns for common credential shapes; primary protection is keeping secrets out of sinks.
_GENERIC_SECRET_PATTERNS = [
    re.compile(r"(?i)(\bbearer[ \t]+)(?:\[REDACTED\]|[A-Za-z0-9._~+/-]+=*)"),
    re.compile(r"(?<![A-Za-z0-9_])sk-[A-Za-z0-9_-]{16,}"),
    re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}"),
    re.compile(r"\bAIza[0-9A-Za-z_-]{25,}"),
]

_ENV_SECRET_KEYS = (
    "LLM_API_KEY",
    "LITELLM_API_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "GEMINI_API_KEY",
    "OPENROUTER_API_KEY",
    "OXEARTH_OWNER_TOKEN",
    "OXEARTH_MCP_TOKEN",
)


class SecretRedactor:
    """Explicit sensitive-value redactor covering multiple encodings and truncated tail prefixes."""

    def __init__(self, secrets: Iterable[str] = ()):
        self._raw_secrets: Set[str] = set()
        self._variants: List[str] = []
        for s in secrets:
            self.register(s)

    @classmethod
    def from_environment(cls, extra: Iterable[str] = ()) -> "SecretRedactor":
        values = [os.environ.get(k, "") for k in _ENV_SECRET_KEYS]
        values.extend(extra)
        return cls(v for v in values if v)

    def register(self, secret: str) -> None:
        if not secret or len(secret) < 4:
            return
        if secret in self._raw_secrets:
            return
        self._raw_secrets.add(secret)
        raw_bytes = secret.encode("utf-8", errors="ignore")
        candidates = {
            secret,
            quote(secret, safe=""),
            json.dumps(secret)[1:-1],
            base64.b64encode(raw_bytes).decode("ascii"),
            raw_bytes.hex(),
        }
        for c in candidates:
            if len(c) >= 4 and c not in self._variants:
                self._variants.append(c)
        # Longest first so overlapping matches collapse cleanly
        self._variants.sort(key=len, reverse=True)

    def redact(self, text: str, max_length: int = 0) -> str:
        """Redact BEFORE truncation, and also strip partial secret prefixes at truncated tail."""
        if not text:
            return text

        text = _PROXY_USERINFO.sub(r"\1[REDACTED]@", text)
        text = _QUERY_SECRET.sub(r"\1[REDACTED]", text)
        text = _CREDENTIAL_HEADER.sub(self._redact_credential_header, text)
        for rx in _GENERIC_SECRET_PATTERNS:
            text = rx.sub(r"\1[REDACTED]" if rx.groups else "[REDACTED]", text)

        spans: List[Tuple[int, int]] = []
        for variant in self._variants:
            start = 0
            while True:
                idx = text.find(variant, start)
                if idx == -1:
                    break
                spans.append((idx, idx + len(variant)))
                start = idx + 1

        if spans:
            spans.sort()
            merged: List[Tuple[int, int]] = [spans[0]]
            for s, e in spans[1:]:
                ps, pe = merged[-1]
                if s <= pe:
                    merged[-1] = (ps, max(pe, e))
                else:
                    merged.append((s, e))
            pieces: List[str] = []
            cursor = 0
            for s, e in merged:
                pieces.append(text[cursor:s])
                pieces.append("[REDACTED]")
                cursor = e
            pieces.append(text[cursor:])
            text = "".join(pieces)

        if max_length > 0 and len(text) > max_length:
            text = text[:max_length]
            text = self._strip_trailing_secret_prefix(text)

        return text

    def redact_obj(self, obj: Any) -> Any:
        """Recursively redact nested dicts, lists, tuples, and strings before logging/streaming."""
        if isinstance(obj, str):
            return self.redact(obj)
        if isinstance(obj, dict):
            return {
                self.redact(k) if isinstance(k, str) else k:
                "[REDACTED]" if isinstance(k, str) and k.lower() in _SECRET_FIELD_NAMES else self.redact_obj(v)
                for k, v in obj.items()
            }
        if isinstance(obj, list):
            return [self.redact_obj(v) for v in obj]
        if isinstance(obj, tuple):
            return tuple(self.redact_obj(v) for v in obj)
        return obj

    @staticmethod
    def _redact_credential_header(match: re.Match[str]) -> str:
        prefix = match[1]
        value = match[0][len(prefix):]
        quote_mark = value[0] if value.startswith(("'", '"')) else ""
        return f"{prefix}{quote_mark}[REDACTED]{quote_mark}"

    def _strip_trailing_secret_prefix(self, truncated: str) -> str:
        """If truncation sliced inside a registered secret, scrub the exposed trailing prefix."""
        for variant in self._variants:
            max_check = min(len(variant) - 1, len(truncated))
            for k in range(max_check, 3, -1):
                if truncated.endswith(variant[:k]):
                    return truncated[:-k] + "[REDACTED]"
        return truncated
