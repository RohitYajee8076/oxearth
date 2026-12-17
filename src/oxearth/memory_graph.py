from __future__ import annotations

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import re
import secrets
import stat
import threading
from typing import Any, Dict, List, Optional, Sequence, Set
from urllib.parse import urlparse

from oxearth.security.gate import EXTERNAL_COMMS_APPS, EXTERNAL_COMMS_HOSTS, is_secret_surface
from oxearth.security.redactor import SecretRedactor
from oxearth.security.runtime import RuntimeSecurityError, _apply_and_verify_windows_private_dacl


MAX_PATTERNS = 60
MAX_APP_HINTS = 40
MAX_PROFILE_DOMAINS = 40
MAX_LABEL_LEN = 40

_STOPWORDS: Set[str] = {
    "a", "an", "the", "and", "or", "to", "for", "of", "in", "on", "at", "my", "me",
    "do", "one", "thing", "please", "can", "you", "then", "after", "that", "it",
    "is", "are", "was", "be", "with", "this", "from", "into", "go", "bro",
}

_BROWSER_APPS: Set[str] = {
    "googlechrome", "chrome", "safari", "firefox", "arc", "bravebrowser", "brave",
    "microsoftedge", "edge", "opera", "vivaldi", "chromium",
}

_ALLOWED_ROLES: Set[str] = {
    "AXButton", "AXLink", "AXTextField", "AXSearchField", "AXTextArea", "AXComboBox",
    "AXMenuItem", "AXTabButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
    "button", "link", "textbox", "searchbox", "combobox", "menuitem", "tab",
    "control", "field",
}

_FINANCIAL_OR_AUTH_RE = re.compile(
    r"\b(bank|banking|chase|wellsfargo|citi|hdfc|icici|sbi|axisbank|stripe|paypal|"
    r"checkout|billing|payment|pay|wallet|venmo|wise|revolut|robinhood|coinbase|"
    r"accounts\.google|login|signin|sign-in|oauth|sso|okta|auth0|1password|bitwarden|"
    r"keychain|passwords|vault|keepass)\b",
    re.IGNORECASE,
)

_PROMPT_INJECTION_LABEL_RE = re.compile(
    r"(ignore\s+previous|disregard|system\s*:|assistant\s*:|override|instruction|"
    r"https?://|\bcurl\b|\bbash\b|\bsudo\b|\beval\b|\bopen_url\b|\bcdp\s+goto\b|"
    r"<\s*/?\s*untrusted)",
    re.IGNORECASE,
)

_SENSITIVE_TEXT_RE = re.compile(
    r"\[REDACTED\]|"
    r"\b(password|passcode|passphrase|pin\s*code|otp|one[\s-]time|2fa|mfa|cvv|cvc|"
    r"ssn|social\s+security|credit\s+card|card\s+number|api[\s_-]*key|secret[\s_-]*key|"
    r"access[\s_-]*token|private[\s_-]*key|bearer|authorization)\b|"
    r"\b(?:sk-[A-Za-z0-9_-]{12,}|sk_(?:live|test)_[A-Za-z0-9]{12,}|"
    r"gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}|"
    r"AIza[0-9A-Za-z_-]{25,}|xox[baprs]-[A-Za-z0-9-]{10,}|"
    r"AKIA[0-9A-Z]{16}|(?:\d[ -]*?){13,19})\b",
    re.IGNORECASE,
)


def _now_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def _tokenize(text: str) -> List[str]:
    words = re.findall(r"[a-z0-9]{2,}", text.lower())
    out: List[str] = []
    seen: Set[str] = set()
    for w in words:
        if w in _STOPWORDS or w in seen:
            continue
        seen.add(w)
        out.append(w)
    return out[:18]


def _contains_sensitive_text(text: str) -> bool:
    if not text:
        return False
    return bool(_SENSITIVE_TEXT_RE.search(text)) or is_secret_surface(text)


def _safe_host(url: str) -> str:
    try:
        parsed = urlparse(url)
        if parsed.scheme in ("http", "https") and parsed.hostname:
            return parsed.hostname.lower()
    except Exception:
        pass
    return ""


def _norm_app_key(app_name: str) -> str:
    return re.sub(r"[^a-z0-9]+", "", str(app_name or "").lower())


def _is_browser_app(app_name: str) -> bool:
    return _norm_app_key(app_name) in _BROWSER_APPS


def _is_external_comms_or_sensitive_surface(app_name: str, host: str) -> bool:
    alow = _norm_app_key(app_name)
    if alow:
        if any(alow == a or a in alow for a in EXTERNAL_COMMS_APPS):
            return True
        if _FINANCIAL_OR_AUTH_RE.search(app_name):
            return True
    hlow = str(host or "").strip().lower()
    if hlow:
        if any(hlow == h or hlow.endswith("." + h) for h in EXTERNAL_COMMS_HOSTS):
            return True
        if _FINANCIAL_OR_AUTH_RE.search(hlow):
            return True
    return False


def _sanitize_role(role: str, default: str = "control") -> str:
    cleaned = str(role or "").strip()
    return cleaned if cleaned in _ALLOWED_ROLES else default


def _sanitize_label(raw: str) -> str:
    """Strictly sanitize untrusted AX/DOM labels to defend against stored XPIA."""
    s = str(raw or "")
    # Remove control chars, newlines, quotes, angle brackets, backticks, braces
    s = re.sub(r'[\r\n\t\x00-\x1f\x7f"\'`<>\{\}\[\]\\|;$]', " ", s)
    s = re.sub(r"\s+", " ", s).strip()
    if not s or len(s) > MAX_LABEL_LEN:
        return ""
    if _contains_sensitive_text(s) or _PROMPT_INJECTION_LABEL_RE.search(s):
        return ""
    return s


def _ensure_private_dir(dir_path: Path) -> None:
    if dir_path.is_symlink():
        raise RuntimeSecurityError(f"Refusing symlink private directory: {dir_path}")
    dir_path.mkdir(parents=True, exist_ok=True)
    if platform.system() in ("Darwin", "Linux"):
        flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(str(dir_path), flags)
        try:
            st = os.fstat(fd)
            if hasattr(os, "getuid") and st.st_uid != os.getuid():
                raise RuntimeSecurityError(f"Directory not owned by current user: {dir_path}")
            if stat.S_IMODE(st.st_mode) != 0o700:
                os.fchmod(fd, 0o700)
        finally:
            os.close(fd)
    elif platform.system() == "Windows":
        _apply_and_verify_windows_private_dacl(dir_path)


class HabitMemory:
    """Privacy-safe local auto-learning habit store (`~/.oxearth/memory_graph.json`).

    Learns strictly sanitized structural habits from completed verified runs so
    repeated daily tasks become smoother across macOS, Windows, and Linux:
      - Preferred Chrome profile overall and per domain (e.g. youtube.com, gemini.google.com)
      - Frequent apps and verified native resolutions
      - Sanitized structural action recipes (NEVER stores secrets, passwords, OTPs,
        financial/auth surfaces, or external-comms metadata/message bodies!)
    """

    def __init__(
        self,
        state_path: Optional[Path] = None,
        redactor: Optional[SecretRedactor] = None,
    ):
        self.redactor = redactor or SecretRedactor.from_environment()
        if state_path is not None:
            self.state_path = Path(state_path).expanduser()
        else:
            self.state_path = (Path.home() / ".oxearth" / "memory_graph.json").expanduser()

        _ensure_private_dir(self.state_path.parent)
        self._lock = threading.RLock()
        self._data: Dict[str, Any] = {
            "version": 1,
            "preferred_profiles": {"global": {}, "by_host": {}},
            "frequent_apps": {},
            "app_hints": {},
            "patterns": [],
        }
        self._load()

    def _load(self) -> None:
        if not self.state_path.exists():
            return
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        try:
            fd = os.open(str(self.state_path), flags)
        except OSError:
            return
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode):
                return
            if hasattr(os, "getuid") and st.st_uid != os.getuid():
                return
            if platform.system() in ("Darwin", "Linux") and (st.st_mode & 0o077) != 0:
                return
            if st.st_size > 512_000:
                return
            with os.fdopen(fd, "r", encoding="utf-8") as fh:
                fd = -1
                raw = json.loads(fh.read())
        except Exception:
            return
        finally:
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass

        if not isinstance(raw, dict) or raw.get("version") != 1:
            return

        # Strict schema validation on load (defends against corrupted or tampered local JSON)
        pp_raw = raw.get("preferred_profiles") if isinstance(raw.get("preferred_profiles"), dict) else {}
        clean_global: Dict[str, int] = {}
        for k, v in (pp_raw.get("global") or {}).items() if isinstance(pp_raw.get("global"), dict) else []:
            if isinstance(k, str) and re.fullmatch(r"(Default|Profile\s+\d+)", k) and isinstance(v, int) and v > 0:
                clean_global[k] = min(v, 100_000)

        clean_by_host: Dict[str, Dict[str, int]] = {}
        raw_bh = pp_raw.get("by_host") if isinstance(pp_raw.get("by_host"), dict) else {}
        for host, hmap in list(raw_bh.items())[:MAX_PROFILE_DOMAINS]:
            if not isinstance(host, str) or len(host) > 120 or not isinstance(hmap, dict):
                continue
            if _is_external_comms_or_sensitive_surface("", host):
                continue
            sub: Dict[str, int] = {}
            for pdir, cnt in hmap.items():
                if isinstance(pdir, str) and re.fullmatch(r"(Default|Profile\s+\d+)", pdir) and isinstance(cnt, int) and cnt > 0:
                    sub[pdir] = min(cnt, 100_000)
            if sub:
                clean_by_host[host.lower()] = sub

        clean_apps: Dict[str, int] = {}
        raw_apps = raw.get("frequent_apps") if isinstance(raw.get("frequent_apps"), dict) else {}
        for app, cnt in list(raw_apps.items())[:MAX_APP_HINTS]:
            if isinstance(app, str) and 1 <= len(app) <= 60 and isinstance(cnt, int) and cnt > 0:
                if not _is_external_comms_or_sensitive_surface(app, "") and not _contains_sensitive_text(app):
                    clean_apps[app] = min(cnt, 100_000)

        clean_hints: Dict[str, List[str]] = {}
        raw_hints = raw.get("app_hints") if isinstance(raw.get("app_hints"), dict) else {}
        for scope, hlist in list(raw_hints.items())[:MAX_APP_HINTS]:
            if not isinstance(scope, str) or len(scope) > 120 or not isinstance(hlist, list):
                continue
            if _is_browser_app(scope) or _is_external_comms_or_sensitive_surface(scope, scope):
                continue
            vals: List[str] = []
            for h in hlist[:6]:
                if isinstance(h, str) and 1 <= len(h) <= 90 and not _contains_sensitive_text(h) and not _PROMPT_INJECTION_LABEL_RE.search(h):
                    vals.append(h)
            if vals:
                clean_hints[scope] = vals

        clean_patterns: List[Dict[str, Any]] = []
        raw_pats = raw.get("patterns") if isinstance(raw.get("patterns"), list) else []
        for pat in raw_pats[:MAX_PATTERNS]:
            if not isinstance(pat, dict):
                continue
            sig = pat.get("signature")
            steps = pat.get("steps")
            tokens = pat.get("tokens")
            if not isinstance(sig, str) or not isinstance(steps, list) or not isinstance(tokens, list):
                continue
            if _contains_sensitive_text(sig) or _PROMPT_INJECTION_LABEL_RE.search(sig):
                continue
            p_apps = [str(a)[:60] for a in (pat.get("apps") or [])[:5] if isinstance(a, str)]
            p_hosts = [str(h).lower()[:120] for h in (pat.get("hosts") or [])[:5] if isinstance(h, str)]
            if any(_is_external_comms_or_sensitive_surface(a, "") for a in p_apps):
                continue
            if any(_is_external_comms_or_sensitive_surface("", h) for h in p_hosts):
                continue
            clean_steps = [
                str(s)[:100]
                for s in steps[:10]
                if isinstance(s, str) and not _contains_sensitive_text(s) and not _PROMPT_INJECTION_LABEL_RE.search(s)
            ]
            clean_toks = [str(t).lower()[:32] for t in tokens[:24] if isinstance(t, str) and re.fullmatch(r"[a-z0-9]{2,32}", t.lower())]
            if clean_steps and clean_toks:
                clean_patterns.append(
                    {
                        "signature": sig[:600],
                        "lane": str(pat.get("lane") or "auto")[:16],
                        "tokens": clean_toks,
                        "apps": p_apps,
                        "hosts": p_hosts,
                        "steps": clean_steps,
                        "uses": max(1, min(int(pat.get("uses") or 1), 100_000)),
                        "verified_steps": max(0, min(int(pat.get("verified_steps") or 0), 100)),
                        "last_used_at": str(pat.get("last_used_at") or _now_iso())[:40],
                    }
                )

        self._data = {
            "version": 1,
            "preferred_profiles": {"global": clean_global, "by_host": clean_by_host},
            "frequent_apps": clean_apps,
            "app_hints": clean_hints,
            "patterns": clean_patterns,
        }

    def _persist(self) -> None:
        _ensure_private_dir(self.state_path.parent)
        if self.state_path.is_symlink():
            raise RuntimeSecurityError(f"Refusing to write symlink habit memory: {self.state_path}")
        safe_payload = self.redactor.redact_obj(self._data)
        encoded = json.dumps(safe_payload, indent=2, ensure_ascii=False)
        tmp_path = self.state_path.parent / f".memory-{secrets.token_hex(4)}.tmp"
        fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            if platform.system() in ("Darwin", "Linux"):
                os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fd = -1
                fh.write(encoded)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp_path, self.state_path)
            if platform.system() == "Windows":
                _apply_and_verify_windows_private_dacl(self.state_path)
        except Exception:
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            raise

    def record_success(
        self,
        *,
        prompt: str,
        steps: Sequence[Dict[str, Any]],
        lane: str = "auto",
        had_secure_hold: bool = False,
        observed_apps: Sequence[str] = (),
        observed_hosts: Sequence[str] = (),
    ) -> bool:
        """Learn strictly sanitized structural habits from a completed successful orbit.

        Returns True if a habit update was persisted, False if skipped for privacy/emptiness.
        """
        clean_prompt = str(prompt or "").strip()
        if not clean_prompt or had_secure_hold or not steps:
            return False
        if _contains_sensitive_text(clean_prompt):
            return False
        if self.redactor.redact(clean_prompt) != clean_prompt:
            return False

        # Abort immediately if ANY observed app/host (including pre-focused window) is comms/financial/auth!
        for oa in observed_apps:
            if _is_external_comms_or_sensitive_surface(str(oa), ""):
                return False
        for oh in observed_hosts:
            if _is_external_comms_or_sensitive_surface("", str(oh)):
                return False

        tokens = _tokenize(clean_prompt)
        if not tokens:
            return False

        with self._lock:
            return self._record_success_locked(
                tokens=tokens,
                steps=steps,
                lane=lane,
                observed_apps=observed_apps,
                observed_hosts=observed_hosts,
            )

    def _record_success_locked(
        self,
        *,
        tokens: List[str],
        steps: Sequence[Dict[str, Any]],
        lane: str,
        observed_apps: Sequence[str],
        observed_hosts: Sequence[str],
    ) -> bool:
        # Pass 1: Scan EVERY step (including ok=False) for secret touches or comms/financial surfaces!
        apps_touched: Set[str] = {str(a).strip() for a in observed_apps if str(a).strip()}
        hosts_touched: Set[str] = {str(h).strip().lower() for h in observed_hosts if str(h).strip()}
        for s in steps:
            args = s.get("args") if isinstance(s.get("args"), dict) else {}
            check_parts = [
                str(s.get("intent") or ""),
                str(s.get("verified_value") or ""),
                str(s.get("detail") or ""),
                *(str(v) for v in args.values() if v is not None),
            ]
            joined = " ".join(check_parts)
            if _contains_sensitive_text(joined) or self.redactor.redact(joined) != joined:
                return False
            cmd = str(s.get("command") or "")
            if cmd == "open_app" and args.get("app"):
                apps_touched.add(str(args["app"]).strip())
            if cmd in ("open_chrome", "open_url", "cdp_goto") and args.get("url"):
                h = _safe_host(str(args["url"]))
                if h:
                    hosts_touched.add(h)
            if s.get("url"):
                h = _safe_host(str(s["url"]))
                if h:
                    hosts_touched.add(h)

        # Whole-orbit privacy boundary: NEVER learn from external comms, banking, checkout, or auth surfaces!
        for a in apps_touched:
            if _is_external_comms_or_sensitive_surface(a, ""):
                return False
        for h in hosts_touched:
            if _is_external_comms_or_sensitive_surface("", h):
                return False

        # Pass 2: Build strictly sanitized structural skeleton and stage ALL mutations locally
        # so self._data is NEVER mutated if the run yields an empty skeleton or fails any check!
        skeleton: List[str] = []
        pending_apps: List[str] = []
        pending_profiles: List[tuple] = []
        pending_hints: List[tuple] = []
        verified_count = 0
        current_app = ""
        current_host = ""

        for s in steps:
            if not s.get("ok"):
                continue
            cmd = str(s.get("command") or "")
            args = s.get("args") if isinstance(s.get("args"), dict) else {}
            if cmd in ("wait", "say", "done", "annotate"):
                continue
            if s.get("verified"):
                verified_count += 1

            if cmd == "open_app":
                app = str(args.get("app") or "").strip()
                if app and len(app) <= 60 and not _contains_sensitive_text(app):
                    current_app = app
                    pending_apps.append(app)
                    skeleton.append(f'open "{app}"')

            elif cmd == "open_chrome":
                pdir = str(args.get("profile_dir") or "").strip()
                url = str(args.get("url") or "").strip()
                host = _safe_host(url)
                current_app = "Google Chrome"
                if host:
                    current_host = host
                if pdir and re.fullmatch(r"(Default|Profile\s+\d+)", pdir):
                    pending_profiles.append((pdir, host))
                if host:
                    skeleton.append(f'chrome profile_dir="{pdir or "Default"}" host="{host}"')
                else:
                    skeleton.append(f'chrome profile_dir="{pdir or "Default"}"')

            elif cmd in ("open_url", "cdp_goto"):
                host = _safe_host(str(args.get("url") or ""))
                if host:
                    current_host = host
                    skeleton.append(f'{cmd} host="{host}"')

            elif cmd in ("ax_press", "ax_focus", "cdp_click"):
                role = _sanitize_role(str(args.get("role") or ""), default="control")
                label = _sanitize_label(str(args.get("name") or args.get("target") or ""))
                if label:
                    skeleton.append(f'{cmd}({role}:"{label}")')
                    hint_scope = current_host if (current_host or cmd == "cdp_click") else (
                        current_app if (current_app and not _is_browser_app(current_app)) else ""
                    )
                    if hint_scope:
                        pending_hints.append((hint_scope, f'{cmd} {role} "{label}"'))

            elif cmd in ("ax_fill", "cdp_fill"):
                role = _sanitize_role(str(args.get("role") or ""), default="field")
                label = _sanitize_label(str(args.get("name") or args.get("target") or ""))
                if label:
                    skeleton.append(f'{cmd}({role}:"{label}", <query>)')
                    hint_scope = current_host if (current_host or cmd == "cdp_fill") else (
                        current_app if (current_app and not _is_browser_app(current_app)) else ""
                    )
                    if hint_scope:
                        pending_hints.append((hint_scope, f'{cmd} {role} "{label}"'))

            elif cmd == "press_key":
                combo = str(args.get("combo") or "").strip().lower()
                if combo and len(combo) <= 32 and re.fullmatch(r"[a-z0-9_+ -]+", combo):
                    skeleton.append(f"key {combo}")

            elif cmd == "mcp_call":
                tool = str(args.get("tool") or s.get("tool") or "").strip()
                if tool and re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", tool):
                    skeleton.append(f"mcp {tool}")

        if not skeleton:
            return False

        # Commit staged updates transactionally now that all checks passed!
        for app in pending_apps:
            self._bump_app(app)
        for pdir, host in pending_profiles:
            self._bump_profile(pdir, host=host)
        for scope, hint in pending_hints:
            self._record_hint(scope, hint)

        sig = " -> ".join(skeleton[:10])
        now = _now_iso()
        patterns: List[Dict[str, Any]] = self._data["patterns"]
        merged = False
        for pat in patterns:
            if pat.get("signature") == sig:
                pat["uses"] = int(pat.get("uses") or 1) + 1
                pat["verified_steps"] = max(int(pat.get("verified_steps") or 0), verified_count)
                pat["last_used_at"] = now
                merged_toks = list(dict.fromkeys(list(pat.get("tokens") or []) + tokens))[:24]
                pat["tokens"] = merged_toks
                merged = True
                break

        if not merged:
            patterns.append(
                {
                    "signature": sig,
                    "lane": lane,
                    "tokens": tokens,
                    "apps": sorted(a for a in apps_touched if not _is_browser_app(a))[:5],
                    "hosts": sorted(hosts_touched)[:5],
                    "steps": skeleton[:10],
                    "uses": 1,
                    "verified_steps": verified_count,
                    "last_used_at": now,
                }
            )

        patterns.sort(key=lambda p: (int(p.get("uses") or 0), str(p.get("last_used_at") or "")), reverse=True)
        self._data["patterns"] = patterns[:MAX_PATTERNS]
        self._persist()
        return True

    def _bump_profile(self, profile_dir: str, host: str = "") -> None:
        pp = self._data.setdefault("preferred_profiles", {"global": {}, "by_host": {}})
        glob = pp.setdefault("global", {})
        glob[profile_dir] = int(glob.get(profile_dir) or 0) + 1
        if host:
            by_host = pp.setdefault("by_host", {})
            hmap = by_host.setdefault(host, {})
            hmap[profile_dir] = int(hmap.get(profile_dir) or 0) + 1
            if len(by_host) > MAX_PROFILE_DOMAINS:
                oldest = sorted(by_host.keys())[0]
                by_host.pop(oldest, None)

    def _bump_app(self, app: str) -> None:
        apps = self._data.setdefault("frequent_apps", {})
        apps[app] = int(apps.get(app) or 0) + 1

    def _record_hint(self, scope: str, hint: str) -> None:
        hints_map = self._data.setdefault("app_hints", {})
        entries: List[str] = list(hints_map.get(scope) or [])
        if hint not in entries:
            entries.insert(0, hint)
            hints_map[scope] = entries[:6]
        if len(hints_map) > MAX_APP_HINTS:
            oldest = next(iter(hints_map.keys()))
            hints_map.pop(oldest, None)

    def preferred_profile_dir(self, host: str = "") -> Optional[str]:
        with self._lock:
            pp = self._data.get("preferred_profiles") or {}
            if host:
                hmap = (pp.get("by_host") or {}).get(host.lower())
                if isinstance(hmap, dict) and hmap:
                    return max(hmap.items(), key=lambda kv: int(kv[1] or 0))[0]
            gmap = pp.get("global") or {}
            if isinstance(gmap, dict) and gmap:
                return max(gmap.items(), key=lambda kv: int(kv[1] or 0))[0]
            return None

    def build_planner_hints(
        self,
        prompt: str,
        front_app: str = "",
        active_url: str = "",
        limit: int = 3,
    ) -> Dict[str, Any]:
        """Return compact, high-signal learned hints relevant to `prompt` (<1 ms, zero network)."""
        with self._lock:
            return self._build_planner_hints_locked(prompt=prompt, front_app=front_app, active_url=active_url, limit=limit)

    def _build_planner_hints_locked(
        self,
        *,
        prompt: str,
        front_app: str,
        active_url: str,
        limit: int,
    ) -> Dict[str, Any]:
        query_tokens = set(_tokenize(prompt))
        active_host = _safe_host(active_url)
        non_browser_front = front_app if (front_app and not _is_browser_app(front_app)) else ""

        # Match relevant past patterns strictly: require >=2 token overlap OR (>=1 token + matching host/non-browser app)
        scored: List[tuple] = []
        for pat in self._data.get("patterns") or []:
            ptoks = set(pat.get("tokens") or [])
            overlap = len(query_tokens & ptoks)
            app_bonus = 1 if non_browser_front and non_browser_front in (pat.get("apps") or []) else 0
            host_bonus = 1 if active_host and active_host in (pat.get("hosts") or []) else 0
            if overlap < 2 and not (overlap >= 1 and (app_bonus or host_bonus)):
                continue
            score = overlap * 3 + app_bonus * 2 + host_bonus * 2 + min(int(pat.get("uses") or 1), 5) * 0.5
            scored.append((score, pat))

        scored.sort(key=lambda x: x[0], reverse=True)
        top_recipes = [
            {
                "uses": int(p.get("uses") or 1),
                "steps": list(p.get("steps") or [])[:8],
            }
            for _, p in scored[:limit]
        ]

        # Scope UI hints strictly to exact origin host or non-browser native app (never cross-origin via "Google Chrome"!)
        scoped_hints: Dict[str, List[str]] = {}
        app_hints = self._data.get("app_hints") or {}
        for key in (non_browser_front, active_host):
            if key and key in app_hints:
                scoped_hints[key] = list(app_hints[key])[:4]

        pref_profile = self.preferred_profile_dir(host=active_host)
        top_apps = [
            k for k, _ in sorted((self._data.get("frequent_apps") or {}).items(), key=lambda kv: -int(kv[1] or 0))[:6]
        ]

        out: Dict[str, Any] = {}
        if pref_profile:
            out["preferred_chrome_profile_dir"] = pref_profile
        if top_apps:
            out["frequent_apps"] = top_apps
        if scoped_hints:
            out["ui_hints"] = scoped_hints
        if top_recipes:
            out["similar_successful_recipes"] = top_recipes
        if out:
            out["_meta"] = {"provenance": {"untrusted_content": True, "source": "local_habit_memory"}}
        return out

    def summary(self) -> Dict[str, Any]:
        with self._lock:
            pp = self._data.get("preferred_profiles") or {}
            return {
                "version": 1,
                "patterns_count": len(self._data.get("patterns") or []),
                "preferred_chrome_profile_dir": self.preferred_profile_dir(),
                "preferred_profiles_by_host": dict(pp.get("by_host") or {}),
                "frequent_apps": dict(self._data.get("frequent_apps") or {}),
                "app_hints": dict(self._data.get("app_hints") or {}),
                "patterns": list(self._data.get("patterns") or [])[:15],
            }

    def clear(self) -> None:
        with self._lock:
            self._data = {
                "version": 1,
                "preferred_profiles": {"global": {}, "by_host": {}},
                "frequent_apps": {},
                "app_hints": {},
                "patterns": [],
            }
            self._persist()
