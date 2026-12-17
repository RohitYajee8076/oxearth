from __future__ import annotations

import re
from typing import Collection, Optional
from urllib.parse import urlsplit

from oxearth.security.gate import SecurityPolicyError, validate_destination_url


_MAILBOX = re.compile(
    r"[A-Za-z0-9_+-]+(?:\.[A-Za-z0-9_+-]+)*@"
    r"(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}"
)


def validate_open_url(
    url: str, *, allow_loopback: bool = False, allow_mailto: bool = True,
    allowed_origins: Optional[Collection[str]] = None,
) -> str:
    """Return a checked origin. Mailto allows one plain address, with no headers, body or escapes."""
    if not url or "\\" in url or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in url):
        raise SecurityPolicyError("Destination URL contains forbidden whitespace, controls, or backslashes.")
    if re.search(r"%(?:00|0a|0d|5c)", url, flags=re.IGNORECASE):
        raise SecurityPolicyError("Destination URL contains a forbidden escaped control or backslash.")
    try:
        parsed = urlsplit(url)
        _ = parsed.port
    except ValueError as exc:
        raise SecurityPolicyError("Invalid destination URL.") from exc
    if parsed.scheme == "mailto":
        address = url.partition(":")[2]
        if (not allow_mailto or (allowed_origins and "mailto:" not in allowed_origins)
                or len(address) > 254 or not _MAILBOX.fullmatch(address)):
            raise SecurityPolicyError("Only a single mailto address without headers or a body is allowed.")
        return "mailto:"
    if parsed.scheme not in {"http", "https"} or not parsed.hostname:
        raise SecurityPolicyError("Only http and https destinations (or a plain mailto address) are allowed.")
    if parsed.username is not None or parsed.password is not None or "%" in parsed.netloc:
        raise SecurityPolicyError("Destination authority must not contain credentials or percent escapes.")
    return validate_destination_url(url, allowed_origins=allowed_origins, allow_loopback=allow_loopback, strict_dns=True)
