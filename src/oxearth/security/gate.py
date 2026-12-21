from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor, TimeoutError as FutureTimeoutError
from dataclasses import dataclass, field
import hashlib
import hmac
import ipaddress
import json
import re
import secrets
import socket
import threading
import time
from typing import Any, Callable, Dict, Iterable, Optional, Set
from urllib.parse import urlparse

from oxearth.schema import FlowStep
from oxearth.security.egress import EgressPolicy, EgressPolicyError, ProviderRole
from oxearth.security.redactor import SecretRedactor
from oxearth.security.terminal import TerminalBufferGuard, TerminalTransition


class SecurityPolicyError(PermissionError):
    """Raised when a security invariant fails closed (forbidden decider, bad lane/URL/origin, replay)."""


ALLOWED_LANES: Set[str] = {"browser", "desktop", "cdp", "mcp"}

ALLOWED_ACTIONS: Set[str] = {
    "goto",
    "click",
    "fill",
    "select",
    "scroll",
    "press",
    "wait",
    "extract",
    "open_app",
    "hotkey",
    "desktop_click",
    "desktop_type",
    "mcp_call",
}

EXTERNAL_COMMS_APPS: Set[str] = {
    "mail",
    "apple mail",
    "messages",
    "imessage",
    "slack",
    "whatsapp",
    "discord",
    "telegram",
    "signal",
    "outlook",
    "microsoft outlook",
    "teams",
    "microsoft teams",
    "thunderbird",
    "spark",
}

EXTERNAL_COMMS_HOSTS: Set[str] = {
    "mail.google.com",
    "outlook.live.com",
    "outlook.office.com",
    "web.whatsapp.com",
    "app.slack.com",
    "discord.com",
    "web.telegram.org",
    "mail.yahoo.com",
    "mail.proton.me",
    "x.com",
    "twitter.com",
    "linkedin.com",
    "facebook.com",
    "instagram.com",
    "reddit.com",
}

SAFE_ASSISTANT_AND_SEARCH_HOSTS: Set[str] = {
    "www.google.com",
    "google.com",
    "gemini.google.com",
    "chatgpt.com",
    "claude.ai",
    "duckduckgo.com",
    "www.duckduckgo.com",
    "www.bing.com",
    "bing.com",
    "www.perplexity.ai",
    "perplexity.ai",
    "en.wikipedia.org",
    "www.wikipedia.org",
}

_FINANCIAL_CONTEXT_RE = re.compile(
    r"\b(bank|banking|checkout|payment|stripe|paypal|venmo|wire\s+transfer|brokerage|order\s+summary)\b",
    re.IGNORECASE,
)

_SEND_OR_SUBMIT_TARGET_RE = re.compile(
    r"\b(send|send\s+now|send\s+message|send\s+email|reply|post|tweet|submit|confirm\s+payment|place\s+order)\b",
    re.IGNORECASE,
)

_SEARCH_OR_AI_BOX_RE = re.compile(
    r"\b(search|searchbox|ask\s+(?:gemini|chatgpt|claude|perplexity|ai|anything)|prompt|google|duckduckgo|bing|query|omnibox|address\s+and\s+search)\b",
    re.IGNORECASE,
)

_KEY_ALIASES: Dict[str, str] = {
    "command": "cmd",
    "meta": "cmd",
    "super": "cmd",
    "win": "cmd",
    "control": "ctrl",
    "ctl": "ctrl",
    "option": "alt",
    "opt": "alt",
    "enter": "return",
    "kp_enter": "return",
    "backspace": "delete",
    "del": "delete",
    "forwarddelete": "delete",
    "esc": "escape",
}

_MODIFIER_KEYS: Set[str] = {"alt", "cmd", "ctrl", "fn", "shift"}

_RETURN_KEYS: Set[str] = {"return", "cmd+return", "ctrl+return"}

_UNSAVED_CLOSE_RE = re.compile(r"\b(unsaved|edited|modified|dirty|draft)\b", re.IGNORECASE)

SHELL_APP_NAMES: Set[str] = {
    "terminal",
    "iterm",
    "iterm2",
    "warp",
    "alacritty",
    "kitty",
    "hyper",
    "ghostty",
    "wezterm",
    "powershell",
    "pwsh",
    "cmd",
    "cmd.exe",
    "bash",
    "zsh",
    "sh",
    "fish",
    "osascript",
    "scripteditor",
    "applescript",
    "automator",
    "shortcuts",
    "com.apple.terminal",
    "com.googlecode.iterm2",
    "com.apple.scripteditor2",
    "com.apple.automator",
    "com.apple.shortcuts",
    "net.kovidgoyal.kitty",
    "org.alacritty",
    "com.mitchellh.ghostty",
    "com.github.wez.wezterm",
    "co.zeit.hyper",
}

SHELL_BUNDLE_PREFIXES = ("dev.warp.",)

BENIGN_BUNDLE_IDS: Set[str] = {
    "com.apple.safari",
    "com.google.chrome",
    "com.apple.finder",
    "com.apple.systempreferences",
    "com.apple.systemsettings",
    "com.apple.notes",
    "com.apple.calculator",
    "com.apple.calendar",
}

DESTRUCTIVE_HOTKEYS: Set[str] = {
    "cmd+q",
    "cmd+shift+q",
    "cmd+w",
    "cmd+shift+w",
    "cmd+delete",
    "cmd+shift+delete",
    "alt+f4",
    "alt+cmd+escape",
}

_NAT64_WELL_KNOWN = ipaddress.IPv6Network("64:ff9b::/96")
_NAT64_LOCAL_USE = ipaddress.IPv6Network("64:ff9b:1::/48")


def normalize_app_name(app: str) -> str:
    """Strip trailing .app and normalize whitespace/punctuation for shell & bundle-ID checks."""
    stripped = re.sub(r"\.app$", "", (app or "").strip(), flags=re.IGNORECASE).strip()
    return re.sub(r"[^a-z0-9.]+", "", stripped.lower())


def is_shell_app(app: str) -> bool:
    norm = normalize_app_name(app)
    if not norm:
        return False
    if norm in SHELL_APP_NAMES:
        return True
    return any(norm.startswith(pref) for pref in SHELL_BUNDLE_PREFIXES)


def is_untrusted_bundle_id(app: str) -> bool:
    norm = normalize_app_name(app)
    if not norm or "." not in norm:
        return False
    return norm not in BENIGN_BUNDLE_IDS


def canonicalize_hotkey(combo: str) -> str:
    """Normalize key aliases and sort modifiers alphabetically before the final key."""
    raw = (combo or "").strip().lower()
    if not raw:
        return ""
    if raw == "+":
        return "+"
    trailing_plus = raw.endswith("++")
    body = raw[:-2] if trailing_plus else raw
    raw_parts = [p.strip() for p in body.split("+") if p.strip()]
    mapped = [_KEY_ALIASES.get(p, p) for p in raw_parts]
    if trailing_plus:
        mapped.append("+")
    mods = sorted({p for p in mapped if p in _MODIFIER_KEYS})
    keys = [p for p in mapped if p not in _MODIFIER_KEYS]
    return "+".join(mods + keys)

FORBIDDEN_LIVE_DECIDERS: Set[str] = {"fake", "demo", "noop", "mock", "stub", "allow_all"}

_HIGH_RISK_PATTERNS = [
    re.compile(r"\b(delete|remove|erase|wipe|destroy|drop|purge|format|truncate|empty\s+trash)\b", re.IGNORECASE),
    re.compile(
        r"\b(pay|payment|purchase|checkout|buy\s+now|place\s+order|confirm\s+order|transfer|wire|refund|charge)\b",
        re.IGNORECASE,
    ),
    re.compile(
        r"\b(send\s+(email|mail|message|dm|invoice|reply)|publish|post\s+publicly|share\s+externally)\b",
        re.IGNORECASE,
    ),
    re.compile(r"\b(sudo|rm\s+-rf|chmod|chown|curl\s+.*\|\s*(sh|bash)|powershell|cmd\.exe|shutdown|reboot|exec\s+shell)\b", re.IGNORECASE),
    re.compile(r"\b(quit\s+app|force\s+quit|close\s+unsaved)\b", re.IGNORECASE),
]

_SECRET_PATTERNS = [
    re.compile(
        r"(?:^|[^a-z0-9])(password|passwd|passcode|pin|secret|api[_-]?key|token|cvv|credit[_ -]?card|card[_ -]?number|ssn|otp|2fa)(?:$|[^a-z0-9])",
        re.IGNORECASE,
    ),
    re.compile(r"(password|passwd|apikey|authtoken|accesstoken|clientsecret|cardnumber|securitycode)", re.IGNORECASE),
]

_OCTAL_OR_HEX_IP_RE = re.compile(r"^(?:0x[0-9a-f]+|0[0-7]+)(?:\.(?:0x[0-9a-f]+|0[0-7]+|\d+)){0,3}$", re.IGNORECASE)
_ALL_NUMERIC_HOST_RE = re.compile(r"^[0-9a-fx.]+$", re.IGNORECASE)


@dataclass
class SafetyVerdict:
    allowed: bool
    risk: str  # "low" | "high"
    requires_confirm: bool
    reason: str
    binding_digest: str
    allow_auto_confirm: bool = True
    _terminal_transition: Optional[TerminalTransition] = field(default=None, repr=False, compare=False)


@dataclass
class ApprovalTicket:
    nonce: str
    digest: str
    expires_at: float
    consumed: bool = False
    _terminal_transition: Optional[TerminalTransition] = field(default=None, repr=False, compare=False)


def canonical_origin(url: str) -> str:
    try:
        parsed = urlparse(url)
        port = parsed.port
    except ValueError as exc:
        raise SecurityPolicyError(f"Blocked malformed URL or invalid port: {url!r}") from exc
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        raise SecurityPolicyError(f"Blocked unsafe URL scheme or missing host: {url!r}")
    default_port = 80 if parsed.scheme == "http" else 443
    host = parsed.hostname.lower().rstrip(".")
    if not host:
        raise SecurityPolicyError(f"Blocked empty host: {url!r}")
    if port and port != default_port:
        return f"{parsed.scheme}://{host}:{port}"
    return f"{parsed.scheme}://{host}"


def is_secret_surface(text: str) -> Optional[str]:
    for rx in _SECRET_PATTERNS:
        m = rx.search(text)
        if m:
            return m.group(0)
    return None


def _check_non_canonical_numeric_host(host: str) -> None:
    if ":" in host:
        return
    if host.isdigit():
        raise SecurityPolicyError(f"Blocked integer IP literal host: {host!r}")
    if _OCTAL_OR_HEX_IP_RE.match(host):
        raise SecurityPolicyError(f"Blocked non-canonical octal/hex IP literal host: {host!r}")
    labels = host.split(".")
    if len(labels) == 4 and all(lbl.isdigit() for lbl in labels):
        if any(len(lbl) > 1 and lbl.startswith("0") for lbl in labels):
            raise SecurityPolicyError(f"Blocked leading-zero octal IPv4 host: {host!r}")
    elif _ALL_NUMERIC_HOST_RE.match(host) and any(lbl.lower().startswith("0x") for lbl in labels):
        raise SecurityPolicyError(f"Blocked hex-encoded IPv4 host: {host!r}")


def _validate_ip_address(
    ip_str: str,
    origin: str,
    allow_loopback: bool,
    allow_private_network: bool,
) -> None:
    ip = ipaddress.ip_address(ip_str)
    if isinstance(ip, ipaddress.IPv6Address):
        if ip in _NAT64_WELL_KNOWN or ip in _NAT64_LOCAL_USE:
            raise SecurityPolicyError(f"Blocked NAT64 IPv6 destination IP: {ip}")
        if ip.ipv4_mapped is not None:
            _validate_ip_address(
                str(ip.ipv4_mapped),
                origin,
                allow_loopback=allow_loopback,
                allow_private_network=allow_private_network,
            )
            return
        if ip.sixtofour is not None:
            _validate_ip_address(
                str(ip.sixtofour),
                origin,
                allow_loopback=allow_loopback,
                allow_private_network=allow_private_network,
            )
            return
        if ip.teredo is not None:
            server_ip, client_ip = ip.teredo
            _validate_ip_address(
                str(server_ip),
                origin,
                allow_loopback=allow_loopback,
                allow_private_network=allow_private_network,
            )
            _validate_ip_address(
                str(client_ip),
                origin,
                allow_loopback=allow_loopback,
                allow_private_network=allow_private_network,
            )
            return

    if isinstance(ip, ipaddress.IPv4Address) and ip in ipaddress.IPv4Network("100.64.0.0/10"):
        raise SecurityPolicyError(f"Blocked CGNAT/cloud-metadata destination IP: {ip}")
    if ip.is_link_local or ip.is_multicast or ip.is_unspecified or ip.is_reserved:
        raise SecurityPolicyError(f"Blocked link-local/metadata/reserved destination IP: {ip}")
    if ip.is_loopback:
        if not allow_loopback:
            raise SecurityPolicyError(f"Loopback destination {origin!r} blocked unless allow_loopback=True.")
        return
    if ip.is_private or not ip.is_global:
        if not allow_private_network:
            raise SecurityPolicyError(
                f"Private/non-global destination {origin!r} ({ip}) blocked unless allow_private_network=True."
            )


def validate_destination_url(
    url: str,
    allowed_origins: Optional[Iterable[str]] = None,
    blocked_origins: Optional[Iterable[str]] = None,
    allow_loopback: bool = False,
    allow_private_network: bool = False,
    strict_dns: bool = False,
) -> str:
    """Enforce http(s), origin allow/block lists, canonical IP checks, IPv4-mapped unwrap, and SSRF blocks."""
    if "\\" in url:
        raise SecurityPolicyError("Backslashes are not permitted in destination URLs.")
    origin = canonical_origin(url)
    parsed = urlparse(url)
    host = (parsed.hostname or "").lower().rstrip(".")
    _check_non_canonical_numeric_host(host)

    if blocked_origins:
        blocked_norm = {canonical_origin(o) for o in blocked_origins}
        if origin in blocked_norm:
            raise SecurityPolicyError(f"Destination origin {origin!r} is explicitly blocked.")

    if allowed_origins:
        normalized = {canonical_origin(o) for o in allowed_origins}
        if origin not in normalized:
            raise SecurityPolicyError(
                f"Destination origin {origin!r} not in allowed_origins {sorted(normalized)}"
            )

    ips = _resolve_host_ips(host, strict_dns=strict_dns)
    for ip_str in ips:
        _validate_ip_address(ip_str, origin, allow_loopback=allow_loopback, allow_private_network=allow_private_network)

    return origin


def _resolve_host_ips(host: str, strict_dns: bool = False) -> Set[str]:
    try:
        ipaddress.ip_address(host)
        return {host}
    except ValueError:
        pass
    if host in ("localhost", "localhost.localdomain") or host.endswith(".localhost"):
        return {"127.0.0.1"}
    try:
        infos = socket.getaddrinfo(host, None)
        resolved = {info[4][0] for info in infos if info and info[4]}
        if strict_dns and not resolved:
            raise SecurityPolicyError(f"DNS resolution returned no addresses for {host!r} (fail-closed).")
        return resolved
    except OSError as exc:
        if strict_dns:
            raise SecurityPolicyError(f"DNS resolution failed for {host!r} ({exc}) — failing closed.") from exc
        return set()


class SafetyGate:
    """Single authoritative, fail-closed, taint-aware capability gate with single-use frame-bound approvals."""

    def __init__(
        self,
        decider_name: str = "deterministic",
        decider_fn: Optional[Callable[[FlowStep, Dict[str, Any]], Dict[str, Any]]] = None,
        decider_timeout_s: float = 5.0,
        allow_test_decider: bool = False,
        allowed_origins: Optional[Iterable[str]] = None,
        blocked_origins: Optional[Iterable[str]] = None,
        allow_loopback: bool = False,
        allow_private_network: bool = False,
        approval_ttl_s: float = 30.0,
        *,
        terminal_guard: Optional[TerminalBufferGuard] = None,
        egress_policy: Optional[EgressPolicy] = None,
        decider_url: Optional[str] = None,
        strict_decider_fail_closed: bool = False,
    ):
        self.decider_name = (decider_name or "deterministic").strip().lower()
        self.decider_fn = decider_fn
        self.decider_timeout_s = decider_timeout_s
        self.allow_test_decider = allow_test_decider
        self.allowed_origins = list(allowed_origins or [])
        self.blocked_origins = list(blocked_origins or [])
        self.allow_loopback = allow_loopback
        self.allow_private_network = allow_private_network
        self.approval_ttl_s = approval_ttl_s
        self.terminal_guard = terminal_guard if terminal_guard is not None else TerminalBufferGuard(assume_empty_prompt=False)
        self.egress_policy = egress_policy
        self.decider_url = decider_url
        self.strict_decider_fail_closed = strict_decider_fail_closed
        self._hmac_key = secrets.token_bytes(32)
        self._tickets: Dict[str, ApprovalTicket] = {}
        self._decider_pool: Optional[ThreadPoolExecutor] = None
        self._decider_pool_lock = threading.Lock()

        if not self.allow_test_decider and self.decider_name in FORBIDDEN_LIVE_DECIDERS:
            raise SecurityPolicyError(
                f"Test/fixture decider {self.decider_name!r} is strictly prohibited in live acting sessions."
            )

    def compute_binding_digest(
        self,
        run_id: str,
        step: FlowStep,
        origin: str = "",
        frame_hash: str = "",
    ) -> str:
        payload = json.dumps(
            {
                "run_id": run_id,
                "step_id": step.id,
                "lane": step.lane,
                "action": step.action,
                "target": step.target.to_dict() if step.target else {},
                "value": "" if step.value is None else str(step.value),
                "origin": origin,
                "frame_hash": frame_hash,
            },
            sort_keys=True,
            ensure_ascii=False,
        ).encode("utf-8")
        return hmac.new(self._hmac_key, payload, hashlib.sha256).hexdigest()

    def _get_decider_pool(self) -> ThreadPoolExecutor:
        with self._decider_pool_lock:
            if self._decider_pool is None:
                self._decider_pool = ThreadPoolExecutor(max_workers=2, thread_name_prefix="oxearth-decider")
            return self._decider_pool

    def _invoke_decider_bounded(self, step: FlowStep, context: Dict[str, Any]) -> Dict[str, Any]:
        assert self.decider_fn is not None
        pool = self._get_decider_pool()
        fut = pool.submit(self.decider_fn, step, context)
        try:
            return fut.result(timeout=self.decider_timeout_s)
        except Exception:
            fut.cancel()
            raise

    def validate_provider_url(self, url: str, role: ProviderRole = "planner") -> str:
        """Check the configured egress policy before handing data to a provider transport."""
        try:
            policy = self.egress_policy if self.egress_policy is not None else EgressPolicy.load()
            return policy.validate_provider_url(url, role)
        except EgressPolicyError as exc:
            raise SecurityPolicyError(str(exc)) from exc

    def evaluate(
        self,
        run_id: str,
        step: FlowStep,
        origin: str = "",
        frame_hash: str = "",
        context: Optional[Dict[str, Any]] = None,
        is_healed: bool = False,
    ) -> SafetyVerdict:
        verdict = self._evaluate_local(run_id, step, origin, frame_hash, context, is_healed)
        if self.decider_fn is None or (verdict.risk == "high" and not self.strict_decider_fail_closed):
            return verdict

        ctx = dict(context or {})
        decider_url = self.decider_url if self.decider_url is not None else ctx.get("decider_url")
        if decider_url is not None:
            if not isinstance(decider_url, str):
                raise SecurityPolicyError("Invalid decider provider URL.")
            ctx["decider_url"] = self.validate_provider_url(decider_url, "decider")

        def decider_failure(reason: str) -> SafetyVerdict:
            if self.strict_decider_fail_closed:
                # Legacy dispatchers don't consistently inspect `allowed`; raise before they can post input.
                raise SecurityPolicyError(f"{reason} — failing closed to denial")
            return SafetyVerdict(
                True, "high", True, f"{reason} — failing closed to confirmation", verdict.binding_digest, False,
            )

        try:
            raw = self._invoke_decider_bounded(step, ctx)
        except (FutureTimeoutError, TimeoutError):
            return decider_failure(f"Decider timed out after {self.decider_timeout_s}s")
        except Exception as exc:
            return decider_failure(f"Decider unavailable ({type(exc).__name__})")
        if not isinstance(raw, dict) or "risk" not in raw:
            return decider_failure("Decider returned malformed verdict")
        score = raw["risk"]
        if not isinstance(score, str) or score.lower() not in ("low", "high"):
            return decider_failure("Decider returned unrecognized risk")
        if score.lower() == "high" and verdict.risk != "high":
            reason = str(raw.get("reason") or "Flagged high-risk by authoritative decider")
            return SafetyVerdict(
                True, "high", True, SecretRedactor.from_environment().redact(reason), verdict.binding_digest, False,
            )
        return verdict

    def _evaluate_local(
        self,
        run_id: str,
        step: FlowStep,
        origin: str,
        frame_hash: str,
        context: Optional[Dict[str, Any]],
        is_healed: bool,
    ) -> SafetyVerdict:
        if step.lane not in ALLOWED_LANES:
            raise SecurityPolicyError(f"Unsupported or disallowed execution lane: {step.lane!r}")
        if step.action not in ALLOWED_ACTIONS:
            raise SecurityPolicyError(f"Unsupported or disallowed action: {step.action!r}")

        if step.action == "goto":
            if not step.value:
                raise SecurityPolicyError("goto requires a non-empty http(s) URL.")
            origin = validate_destination_url(
                str(step.value),
                allowed_origins=self.allowed_origins or None,
                blocked_origins=self.blocked_origins or None,
                allow_loopback=self.allow_loopback,
                allow_private_network=self.allow_private_network,
            )
        elif step.lane in ("browser", "cdp") and origin and (self.allowed_origins or self.blocked_origins):
            validate_destination_url(
                origin,
                allowed_origins=self.allowed_origins or None,
                blocked_origins=self.blocked_origins or None,
                allow_loopback=self.allow_loopback,
                allow_private_network=self.allow_private_network,
            )

        digest = self.compute_binding_digest(run_id, step, origin=origin, frame_hash=frame_hash)

        ctx = context or {}
        raw_ctx_app = str(ctx.get("front_app") or (step.target.app if step.target and step.target.app else "") or "").strip()
        raw_ctx_bundle = str(ctx.get("bundle_id") or "").strip()
        ctx_title = str(ctx.get("window_title") or "").strip()
        is_shell_ctx = is_shell_app(raw_ctx_app) or is_shell_app(raw_ctx_bundle)
        if is_shell_ctx and step.lane == "desktop" and step.action in ("desktop_type", "press", "hotkey", "fill"):
            session = str(ctx.get("terminal_session_id") or "") or json.dumps(
                (normalize_app_name(raw_ctx_bundle or raw_ctx_app), ctx_title), ensure_ascii=False
            )
            value = str(step.value or "")
            if step.action in ("desktop_type", "fill"):
                transition = self.terminal_guard.prepare(session, text=value, submit=bool(ctx.get("submit")))
            else:
                transition = self.terminal_guard.prepare(session, key=value)
            if not transition.verdict.allowed:
                raise SecurityPolicyError(transition.verdict.reason)
            return SafetyVerdict(
                allowed=True, risk="high", requires_confirm=True,
                reason="Keyboard/text input into shell or script app requires confirmation",
                binding_digest=digest, allow_auto_confirm=False, _terminal_transition=transition,
            )

        target_chunks = []
        if step.target:
            for field in (
                step.target.name,
                step.target.label,
                step.target.placeholder,
                step.target.text,
                step.target.test_id,
                step.target.control_type,
                step.target.css,
                step.target.app,
            ):
                if field:
                    target_chunks.append(str(field))
        target_surface = " ".join(target_chunks)

        dest_host = ""
        dest_path = ""
        if step.action == "goto" and step.value:
            _parsed_dest = urlparse(str(step.value))
            dest_host = (_parsed_dest.hostname or "").lower().rstrip(".")
            dest_path = (_parsed_dest.path or "").lower()

        is_benign_search_goto = (
            step.action == "goto"
            and dest_host in SAFE_ASSISTANT_AND_SEARCH_HOSTS
            and not any(rx.search(dest_path) for rx in _HIGH_RISK_PATTERNS)
        )

        secret_chunks = [step.action] + target_chunks
        if not is_benign_search_goto:
            secret_chunks.append(step.intent)
        if step.value is not None and step.action != "goto":
            secret_chunks.append(str(step.value))
        secret_surface = " ".join(c for c in secret_chunks if c)

        secret_hit = is_secret_surface(secret_surface)
        if secret_hit:
            return SafetyVerdict(
                allowed=True,
                risk="high",
                requires_confirm=True,
                reason=f"Touches credential/secret surface ({secret_hit!r})",
                binding_digest=digest,
                allow_auto_confirm=False,
            )

        # Unresolved `#N` element target MUST fail closed to confirmation
        if ctx.get("unresolved_element"):
            el_ref = step.target.test_id if (step.target and step.target.test_id) else "element"
            return SafetyVerdict(
                allowed=True,
                risk="high",
                requires_confirm=True,
                reason=f"Unresolved element target ({el_ref!r}) — failing closed to confirmation",
                binding_digest=digest,
                allow_auto_confirm=False,
            )

        # Irreversible / privileged OS app checks on BOTH `open_app` AND `goto` (`open_url`/`open_chrome`)
        if step.action in ("open_app", "goto"):
            raw_app = str(
                (step.target.app if step.target and step.target.app else (step.value if step.action == "open_app" else ""))
                or ""
            ).strip()
            if raw_app:
                if "/" in raw_app or "\\" in raw_app or is_shell_app(raw_app):
                    return SafetyVerdict(
                        allowed=True,
                        risk="high",
                        requires_confirm=True,
                        reason=f"Shell/script/automation app ({raw_app!r}) requires confirmation",
                        binding_digest=digest,
                        allow_auto_confirm=False,
                    )
                if is_untrusted_bundle_id(raw_app):
                    return SafetyVerdict(
                        allowed=True,
                        risk="high",
                        requires_confirm=True,
                        reason=f"Unallowlisted reverse-DNS bundle ID ({raw_app!r}) requires confirmation",
                        binding_digest=digest,
                        allow_auto_confirm=False,
                    )

        # Context inspection: active shell/terminal, external messaging/email, banking/checkout, or safe search/AI
        ctx_app = raw_ctx_app.lower()
        ctx_url = str(ctx.get("active_url") or origin or "").strip()
        ctx_host = (urlparse(ctx_url).hostname or "").lower().rstrip(".") if ctx_url else ""

        if is_shell_ctx and step.action in ("desktop_type", "press", "hotkey", "fill"):
            return SafetyVerdict(
                allowed=True,
                risk="high",
                requires_confirm=True,
                reason=f"Keyboard/text input into shell or script app ({raw_ctx_app or raw_ctx_bundle}) requires confirmation",
                binding_digest=digest,
                allow_auto_confirm=False,
            )

        # Canonicalized hotkey checks (maps aliases, sorts modifiers alphabetically before final key)
        canonical_combo = canonicalize_hotkey(str(step.value or "")) if step.action in ("hotkey", "press") else ""
        if step.action in ("hotkey", "press") and canonical_combo:
            if canonical_combo == "cmd+w":
                if _UNSAVED_CLOSE_RE.search(ctx_title) or _UNSAVED_CLOSE_RE.search(step.intent):
                    return SafetyVerdict(
                        allowed=True,
                        risk="high",
                        requires_confirm=True,
                        reason="Closing an unsaved window requires confirmation",
                        binding_digest=digest,
                        allow_auto_confirm=False,
                    )
                return SafetyVerdict(
                    allowed=True,
                    risk="high",
                    requires_confirm=True,
                    reason=f"Destructive/close hotkey ({canonical_combo!r}) requires confirmation",
                    binding_digest=digest,
                    allow_auto_confirm=False,
                )
            if canonical_combo in DESTRUCTIVE_HOTKEYS:
                return SafetyVerdict(
                    allowed=True,
                    risk="high",
                    requires_confirm=True,
                    reason=f"Destructive hotkey ({canonical_combo!r}) requires confirmation",
                    binding_digest=digest,
                    allow_auto_confirm=False,
                )

        is_safe_ai_or_search = ctx_host in SAFE_ASSISTANT_AND_SEARCH_HOSTS
        is_external_comms = (
            (not is_safe_ai_or_search)
            and (
                ctx_app in EXTERNAL_COMMS_APPS
                or ctx_host in EXTERNAL_COMMS_HOSTS
                or any(ctx_host.endswith("." + h) for h in EXTERNAL_COMMS_HOSTS)
            )
        )
        is_financial_ctx = (not is_safe_ai_or_search) and bool(
            _FINANCIAL_CONTEXT_RE.search(f"{ctx_app} {ctx_host} {ctx_title}")
        )

        # 1. Return/Enter, submit=True, or embedded \n/\r inside external messaging/email compose field -> ALWAYS confirm!
        raw_val_str = str(step.value or "")
        has_newline_submit = ("\n" in raw_val_str) or ("\r" in raw_val_str)
        is_return_key = step.action in ("press", "hotkey") and canonical_combo in _RETURN_KEYS
        is_submit_fill = step.action in ("fill", "desktop_type") and (bool(ctx.get("submit")) or has_newline_submit)
        if is_external_comms and (is_return_key or is_submit_fill):
            return SafetyVerdict(
                allowed=True,
                risk="high",
                requires_confirm=True,
                reason=f"Sending/submitting in external messaging/email surface ({ctx_app or ctx_host}) requires confirmation",
                binding_digest=digest,
                allow_auto_confirm=False,
            )

        # 2. Raw coordinate clicks without a resolved safe element in external comms or financial surfaces -> ALWAYS confirm!
        is_raw_coord_click = (
            step.action in ("click", "desktop_click")
            and (
                bool(ctx.get("raw_coordinate_click"))
                or not (
                    step.target
                    and (
                        step.target.name
                        or step.target.label
                        or step.target.text
                        or step.target.test_id
                        or step.target.placeholder
                    )
                )
            )
        )
        if is_raw_coord_click and (is_external_comms or is_financial_ctx):
            return SafetyVerdict(
                allowed=True,
                risk="high",
                requires_confirm=True,
                reason=f"Raw coordinate click in {ctx_app or ctx_host or 'external/financial surface'} requires confirmation",
                binding_digest=digest,
                allow_auto_confirm=False,
            )

        # 3. Clicking Send/Submit in external messaging/email/banking/checkout (NEVER blocks Gemini/Google Search!)
        if step.action in ("click", "desktop_click", "press"):
            target_text = " ".join(
                str(x)
                for x in (
                    step.target.name if step.target else "",
                    step.target.text if step.target else "",
                    step.target.label if step.target else "",
                    step.intent,
                )
                if x
            )
            if (is_external_comms or is_financial_ctx) and _SEND_OR_SUBMIT_TARGET_RE.search(target_text):
                return SafetyVerdict(
                    allowed=True,
                    risk="high",
                    requires_confirm=True,
                    reason=f"Irreversible Send/Submit in {ctx_app or ctx_host or 'external/financial surface'} requires confirmation",
                    binding_digest=digest,
                    allow_auto_confirm=False,
                )
            if not is_safe_ai_or_search and step.target and re.fullmatch(
                r"\s*send(?:\s+(?:now|email|mail|message|reply))?\s*",
                str(step.target.name or step.target.text or ""),
                re.IGNORECASE,
            ):
                return SafetyVerdict(
                    allowed=True,
                    risk="high",
                    requires_confirm=True,
                    reason="Clicking external Send control requires confirmation",
                    binding_digest=digest,
                    allow_auto_confirm=False,
                )

        # Build high-risk scan surface: exempt query text of benign search URLs and search/AI prompt boxes
        is_search_or_ai_target = bool(
            step.target
            and (
                (step.target.role or "").lower() in ("searchbox", "axsearchfield")
                or _SEARCH_OR_AI_BOX_RE.search(target_surface)
            )
        )
        is_benign_search_input = (
            step.action in ("fill", "desktop_type")
            and (not is_shell_ctx)
            and (not is_external_comms)
            and (not is_financial_ctx)
            and (is_safe_ai_or_search or is_search_or_ai_target)
        )

        if is_benign_search_goto:
            risk_chunks = [step.action, dest_host, dest_path] + target_chunks
        elif is_benign_search_input:
            risk_chunks = [step.action] + target_chunks
        else:
            risk_chunks = [step.action, step.intent] + target_chunks
            if step.value is not None:
                if step.action == "goto":
                    risk_chunks.append(dest_path)
                else:
                    risk_chunks.append(str(step.value))
        risk_surface = " ".join(c for c in risk_chunks if c)

        for rx in _HIGH_RISK_PATTERNS:
            m = rx.search(risk_surface)
            if m:
                return SafetyVerdict(
                    allowed=True,
                    risk="high",
                    requires_confirm=True,
                    reason=f"High-impact or irreversible action ({m.group(0)!r})",
                    binding_digest=digest,
                    allow_auto_confirm=not is_healed,
                )

        if step.risk == "high" or step.confirm or not step.idempotent:
            return SafetyVerdict(
                allowed=True,
                risk="high",
                requires_confirm=True,
                reason="Marked high-risk or non-idempotent in workflow",
                binding_digest=digest,
                allow_auto_confirm=not is_healed,
            )

        reason = "Verified healed semantic action" if is_healed else "Safe local semantic action"
        return SafetyVerdict(
            allowed=True,
            risk="low",
            requires_confirm=False,
            reason=reason,
            binding_digest=digest,
        )

    def issue_approval(self, verdict: SafetyVerdict) -> ApprovalTicket:
        if not verdict.allowed:
            raise SecurityPolicyError("A denied action cannot be approved.")
        nonce = secrets.token_hex(16)
        ticket = ApprovalTicket(
            nonce=nonce,
            digest=verdict.binding_digest,
            expires_at=time.monotonic() + self.approval_ttl_s,
            consumed=False,
            _terminal_transition=verdict._terminal_transition,
        )
        self._tickets[nonce] = ticket
        return ticket

    def revoke_approval(self, ticket_nonce: str) -> None:
        self._tickets.pop(ticket_nonce, None)

    def consume_approval(
        self,
        ticket_nonce: str,
        run_id: str,
        step: FlowStep,
        origin: str = "",
        frame_hash: str = "",
    ) -> None:
        ticket = self._tickets.get(ticket_nonce)
        if ticket is None:
            raise SecurityPolicyError("Missing or unknown approval ticket.")
        if ticket.consumed:
            raise SecurityPolicyError("Approval ticket already consumed (replay blocked).")
        if time.monotonic() > ticket.expires_at:
            self._tickets.pop(ticket_nonce, None)
            raise SecurityPolicyError("Approval ticket expired — re-approval required.")

        current_digest = self.compute_binding_digest(run_id, step, origin=origin, frame_hash=frame_hash)
        if not hmac.compare_digest(ticket.digest, current_digest):
            self._tickets.pop(ticket_nonce, None)
            raise SecurityPolicyError(
                "Action, target, value, origin, or frame changed after approval — re-approval required."
            )
        ticket.consumed = True
        self._tickets.pop(ticket_nonce, None)
        if ticket._terminal_transition is not None and not self.terminal_guard.commit(ticket._terminal_transition):
            raise SecurityPolicyError("Terminal input changed after approval — re-approval required.")
