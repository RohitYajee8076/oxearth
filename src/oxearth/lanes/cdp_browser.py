from __future__ import annotations

import asyncio
import hashlib
import json
from pathlib import Path
import platform
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urljoin, urlparse

import httpx
from playwright.async_api import Browser, BrowserContext, Locator, Page, Playwright, async_playwright

from oxearth.security.gate import SecurityPolicyError, validate_destination_url


def _default_chrome_local_state_path() -> Path:
    sys_name = platform.system()
    if sys_name == "Darwin":
        return Path.home() / "Library" / "Application Support" / "Google" / "Chrome" / "Local State"
    if sys_name == "Windows":
        return Path.home() / "AppData" / "Local" / "Google" / "Chrome" / "User Data" / "Local State"
    return Path.home() / ".config" / "google-chrome" / "Local State"


def discover_chrome_profiles(local_state_path: Optional[Path] = None) -> List[Dict[str, str]]:
    """Dynamically read installed Chrome profiles from Chrome's `Local State` JSON (zero hardcoded emails)."""
    path = (local_state_path or _default_chrome_local_state_path()).expanduser()
    if not path.is_file() or path.is_symlink():
        return []
    try:
        data = json.loads(path.read_text(encoding="utf-8", errors="ignore"))
    except Exception:
        return []
    info_cache = data.get("profile", {}).get("info_cache", {})
    if not isinstance(info_cache, dict):
        return []

    profiles: List[Dict[str, str]] = []
    for dir_name, meta in info_cache.items():
        if not isinstance(meta, dict):
            continue
        profiles.append(
            {
                "dir": str(dir_name),
                "name": str(meta.get("name") or dir_name),
                "email": str(meta.get("user_name") or ""),
                "gaia_name": str(meta.get("gaia_name") or meta.get("shortcut_name") or ""),
            }
        )
    profiles.sort(key=lambda p: (0 if p["dir"] == "Default" else 1, p["dir"]))
    return profiles


def resolve_chrome_profile(
    query: str,
    local_state_path: Optional[Path] = None,
    profiles: Optional[List[Dict[str, str]]] = None,
) -> Optional[Dict[str, str]]:
    """Resolve a user-supplied profile name, email, or directory against discovered Chrome profiles."""
    q = (query or "").strip().lower()
    if not q:
        return None
    items = profiles if profiles is not None else discover_chrome_profiles(local_state_path=local_state_path)
    if not items:
        return None

    # 1. Exact match on email, dir, name, or gaia_name
    for p in items:
        if q in (
            p.get("email", "").lower(),
            p.get("dir", "").lower(),
            p.get("name", "").lower(),
            p.get("gaia_name", "").lower(),
        ):
            return dict(p)

    # 2. Exact match on email local-part (before @)
    for p in items:
        email = p.get("email", "").lower()
        if "@" in email and q == email.split("@", 1)[0]:
            return dict(p)

    # 3. Substring match on email, name, gaia_name, dir
    for p in items:
        haystack = " ".join(
            [
                p.get("email", "").lower(),
                p.get("name", "").lower(),
                p.get("gaia_name", "").lower(),
                p.get("dir", "").lower(),
            ]
        )
        if q in haystack:
            return dict(p)

    return None


def _validate_loopback_cdp_url(cdp_url: str) -> str:
    parsed = urlparse(cdp_url)
    host = (parsed.hostname or "").lower()
    if parsed.scheme not in ("http", "ws") or host not in ("127.0.0.1", "localhost", "::1"):
        raise SecurityPolicyError(f"CDP endpoint must be loopback-only (127.0.0.1/localhost): {cdp_url!r}")
    return cdp_url


_READ_DOM_JS = """
() => {
  const SECRET_RE = /(?:^|[^a-z0-9])(password|passwd|passcode|pin|cvv|ssn|api[_-]?key|secret|token|otp|2fa|card[_-]?number|security[_-]?code)(?:$|[^a-z0-9])|(password|passwd|apikey|authtoken|accesstoken|clientsecret|cardnumber|securitycode)/i;

  const getLabel = (el) => {
    if (el.id) {
      const lbl = document.querySelector(`label[for="${CSS.escape(el.id)}"]`);
      if (lbl && lbl.innerText) return lbl.innerText.trim();
    }
    const parentLabel = el.closest('label');
    if (parentLabel && parentLabel.innerText) return parentLabel.innerText.trim();
    return el.getAttribute('aria-label') || '';
  };

  const isSecretField = (el) => {
    const tag = (el.tagName || '').toLowerCase();
    if (tag === 'input' && (el.getAttribute('type') || '').toLowerCase() === 'password') return true;
    const ac = (el.getAttribute('autocomplete') || '').toLowerCase();
    if (ac.includes('password') || ac.includes('cc-') || ac.includes('one-time-code')) return true;
    const hint = [
      el.getAttribute('name') || '',
      el.getAttribute('id') || '',
      el.getAttribute('aria-label') || '',
      el.getAttribute('placeholder') || '',
      el.getAttribute('data-testid') || '',
      getLabel(el),
    ].join(' ');
    return SECRET_RE.test(hint);
  };

  const isVisible = (el) => {
    const rect = el.getBoundingClientRect();
    const style = window.getComputedStyle(el);
    return rect.width > 0 && rect.height > 0 && style.visibility !== 'hidden' && style.display !== 'none';
  };

  const inferRole = (el) => {
    const explicit = el.getAttribute('role');
    if (explicit) return explicit;
    if (el.isContentEditable) return 'textbox';
    const tag = el.tagName.toLowerCase();
    if (tag === 'button') return 'button';
    if (tag === 'a' && el.hasAttribute('href')) return 'link';
    if (tag === 'textarea') return 'textbox';
    if (tag === 'select') return 'combobox';
    if (tag === 'input') {
      const t = (el.getAttribute('type') || 'text').toLowerCase();
      if (['button', 'submit', 'reset'].includes(t)) return 'button';
      if (t === 'search') return 'searchbox';
      if (t === 'checkbox') return 'checkbox';
      if (t === 'radio') return 'radio';
      return 'textbox';
    }
    return tag;
  };

  const selector = 'button, a[href], input, textarea, select, [contenteditable="true"], [role="button"], [role="link"], [role="textbox"], [role="searchbox"], [role="combobox"], [role="tab"], [role="menuitem"]';
  const nodes = Array.from(document.querySelectorAll(selector)).filter(isVisible);
  let maskedSecretCount = 0;
  const elements = [];

  for (const el of nodes.slice(0, 65)) {
    if (isSecretField(el)) {
      maskedSecretCount += 1;
      continue;
    }
    const idx = elements.length + 1;
    el.setAttribute('data-oxearth-idx', `#${idx}`);
    const tag = el.tagName.toLowerCase();
    const role = inferRole(el);
    const label = getLabel(el);
    const placeholder = el.getAttribute('placeholder') || el.getAttribute('data-placeholder') || '';
    const isEditable = tag === 'input' || tag === 'textarea' || tag === 'select' || el.isContentEditable;
    const rawText = (el.innerText || '').replace(/\\s+/g, ' ').trim();
    const name = (el.getAttribute('aria-label') || label || (!isEditable ? rawText.slice(0, 80) : '') || placeholder || el.getAttribute('name') || '').trim();
    let value = '';
    if (tag === 'input' || tag === 'textarea' || tag === 'select') {
      value = String(el.value || '').slice(0, 120);
    } else if (el.isContentEditable) {
      value = rawText.slice(0, 120);
    }
    elements.push({
      id: `#${idx}`,
      role,
      tag,
      name,
      placeholder,
      value,
    });
  }

  const excerpt = (document.body ? document.body.innerText : '').replace(/\\s+/g, ' ').trim().slice(0, 1200);
  return {
    url: window.location.href,
    title: document.title || '',
    excerpt,
    masked_secret_fields: maskedSecretCount,
    elements,
  };
}
"""


class LiveBrowserLane:
    """Async Playwright/CDP browser lane supporting loopback CDP attach or isolated parallel background orbits."""

    def __init__(
        self,
        headless: bool = True,
        cdp_url: Optional[str] = None,
        prefer_cdp: bool = False,
        allowed_origins: Optional[List[str]] = None,
        blocked_origins: Optional[List[str]] = None,
        allow_loopback: bool = False,
        allow_private_network: bool = False,
        action_timeout_ms: int = 5000,
    ):
        self.headless = headless
        self.cdp_url = _validate_loopback_cdp_url(cdp_url) if cdp_url else None
        self.prefer_cdp = prefer_cdp
        self.allowed_origins = list(allowed_origins or [])
        self.blocked_origins = list(blocked_origins or [])
        self.allow_loopback = allow_loopback
        self.allow_private_network = allow_private_network
        self.action_timeout_ms = action_timeout_ms

        self._pw: Optional[Playwright] = None
        self._browser: Optional[Browser] = None
        self._context: Optional[BrowserContext] = None
        self._page: Optional[Page] = None
        self._owns_browser: bool = False
        self.attached_cdp: bool = False

    async def _probe_cdp(self, endpoint: str) -> bool:
        try:
            async with httpx.AsyncClient(timeout=0.25) as client:
                resp = await client.get(f"{endpoint.rstrip('/')}/json/version")
                return resp.status_code == 200
        except Exception:
            return False

    async def _validate_destination(self, url: str) -> None:
        await asyncio.to_thread(
            validate_destination_url,
            url,
            allowed_origins=self.allowed_origins or None,
            blocked_origins=self.blocked_origins or None,
            allow_loopback=self.allow_loopback,
            allow_private_network=self.allow_private_network,
            strict_dns=True,
        )

    async def _install_network_guard(self, context: BrowserContext) -> None:
        """Validate every navigation, subresource, and 3xx redirect target before Chromium connects,
        passing safe 3xx responses back to Chromium so SOP/CORS and credential stripping stay native."""

        async def _route_handler(route: Any) -> None:
            req_url = route.request.url
            if req_url in ("about:blank", "about:srcdoc"):
                await route.continue_()
                return
            try:
                await self._validate_destination(req_url)
            except SecurityPolicyError:
                await route.abort("blockedbyclient")
                return

            try:
                resp = await route.fetch(max_redirects=0)
                try:
                    if resp.status in (301, 302, 303, 307, 308):
                        loc = resp.headers.get("location") or resp.headers.get("Location")
                        if loc:
                            try:
                                await self._validate_destination(urljoin(req_url, loc))
                            except SecurityPolicyError:
                                await route.abort("blockedbyclient")
                                return
                    await route.fulfill(response=resp)
                finally:
                    await resp.dispose()
            except Exception:
                try:
                    await route.abort("failed")
                except Exception:
                    pass

        await context.route("**/*", _route_handler)

    async def start(self) -> None:
        if self._page is not None:
            return
        # Acquire the driver handle even if cancellation arrives during the startup handshake.
        startup = asyncio.create_task(async_playwright().start())
        try:
            self._pw = await asyncio.shield(startup)

            target_cdp = self.cdp_url or ("http://127.0.0.1:9222" if self.prefer_cdp else None)
            if target_cdp and await self._probe_cdp(target_cdp):
                try:
                    self._browser = await self._pw.chromium.connect_over_cdp(target_cdp)
                    self._owns_browser = False
                    self.attached_cdp = True
                    self._context = (
                        self._browser.contexts[0]
                        if self._browser.contexts
                        else await self._browser.new_context(viewport={"width": 1280, "height": 820})
                    )
                    await self._install_network_guard(self._context)
                    self._page = await self._context.new_page()
                    return
                except Exception:
                    self._browser = None
                    self.attached_cdp = False

            self._owns_browser = True
            self._browser = await self._launch_browser(self._pw)
            self._context = await self._browser.new_context(viewport={"width": 1280, "height": 820})
            await self._install_network_guard(self._context)
            self._page = await self._context.new_page()
        except asyncio.CancelledError:
            if self._pw is None:
                try:
                    self._pw = await startup
                except Exception:
                    pass
            await self.close()
            raise
        except Exception:
            await self.close()
            raise

    async def _launch_browser(self, pw: Playwright) -> Browser:
        channels: List[Optional[str]] = ["chrome"]
        if platform.system() == "Windows":
            channels.append("msedge")
        channels.append(None)
        last_err: Optional[Exception] = None
        for ch in channels:
            try:
                kwargs: Dict[str, Any] = {"headless": self.headless}
                if ch:
                    kwargs["channel"] = ch
                return await pw.chromium.launch(**kwargs)
            except Exception as exc:
                last_err = exc
        raise RuntimeError(
            f"Could not launch Chrome/Edge/Chromium: {last_err}. Install Chrome or run `playwright install chromium`."
        )

    async def _ensure_page(self) -> Page:
        if self._page is None:
            await self.start()
        assert self._page is not None
        return self._page

    async def goto(self, url: str) -> Dict[str, Any]:
        """Validate URL before navigation AND re-validate final post-redirect URL (fail-closed SSRF defense)."""
        await self._validate_destination(url)
        page = await self._ensure_page()
        try:
            await page.goto(url, wait_until="domcontentloaded", timeout=max(self.action_timeout_ms, 15000))
        except Exception as exc:
            return {
                "ok": False,
                "verified": False,
                "url": page.url or "",
                "detail": f"Navigation failed for {url!r}: {exc}",
            }
        final_url = page.url or ""
        try:
            await self._validate_destination(final_url)
        except SecurityPolicyError:
            try:
                await page.goto("about:blank")
            except Exception:
                pass
            raise
        title = await page.title()
        return {"ok": True, "verified": True, "url": final_url, "title": title}

    async def read_dom(self) -> Dict[str, Any]:
        """Return compact interactive elements, visible excerpt, and deterministic DOM hash."""
        page = await self._ensure_page()
        snap = await page.evaluate(_READ_DOM_JS)
        digest_src = json.dumps(
            {
                "url": snap.get("url", ""),
                "title": snap.get("title", ""),
                "excerpt": snap.get("excerpt", ""),
                "elements": [(e.get("role"), e.get("name"), e.get("value")) for e in snap.get("elements", [])],
            },
            sort_keys=True,
            ensure_ascii=False,
        ).encode("utf-8")
        snap["dom_hash"] = hashlib.sha256(digest_src).hexdigest()[:16]
        snap["_meta"] = {"provenance": {"untrusted_content": True, "source": "cdp_dom"}}
        return snap

    async def _resolve_locator(self, page: Page, target: str, editable_only: bool = False) -> Optional[Locator]:
        t = (target or "").strip()
        if not t:
            return None

        candidates: List[Locator] = []
        if t.startswith("#") and t[1:].isdigit():
            candidates.append(page.locator(f'[data-oxearth-idx="{t}"]'))

        if editable_only:
            candidates.extend(
                [
                    page.get_by_label(t, exact=False),
                    page.get_by_placeholder(t, exact=False),
                    page.get_by_role("textbox", name=t),
                    page.get_by_role("searchbox", name=t),
                    page.get_by_role("combobox", name=t),
                ]
            )
        else:
            candidates.extend(
                [
                    page.get_by_role("button", name=t),
                    page.get_by_role("link", name=t),
                    page.get_by_role("tab", name=t),
                    page.get_by_role("menuitem", name=t),
                    page.get_by_label(t, exact=False),
                    page.get_by_placeholder(t, exact=False),
                    page.get_by_text(t, exact=False),
                ]
            )

        # CSS fallback (wrapped carefully so plain text targets never raise selector syntax errors)
        candidates.append(page.locator(t))

        for loc in candidates:
            try:
                count = await loc.count()
                if count <= 0:
                    continue
                for i in range(min(count, 5)):
                    ith = loc.nth(i)
                    if await ith.is_visible():
                        if editable_only:
                            is_ed = await ith.evaluate(
                                """(el) => {
                                    const tag = (el.tagName || '').toLowerCase();
                                    return tag === 'input' || tag === 'textarea' || el.isContentEditable;
                                }"""
                            )
                            if not is_ed:
                                continue
                        return ith
            except Exception:
                continue
        return None

    async def click(self, target: str) -> Dict[str, Any]:
        page = await self._ensure_page()
        loc = await self._resolve_locator(page, target, editable_only=False)
        if loc is None:
            return {"ok": False, "verified": False, "detail": f"Element not found or not visible: {target!r}"}
        try:
            await loc.click(timeout=self.action_timeout_ms)
            return {
                "ok": True,
                "verified": True,
                "target": target,
                "url": page.url,
                "title": await page.title(),
                "detail": f"Clicked {target!r}",
            }
        except Exception as exc:
            return {"ok": False, "verified": False, "detail": f"Click failed for {target!r}: {exc}"}

    async def _read_element_value(self, loc: Locator) -> Tuple[bool, bool, str]:
        info = await loc.evaluate(
            """(el) => {
                const tag = (el.tagName || '').toLowerCase();
                if (tag === 'input' || tag === 'textarea' || tag === 'select') {
                    return {
                        editable: !el.disabled && !el.readOnly,
                        isContentEditable: false,
                        value: String(el.value ?? ''),
                    };
                }
                if (el.isContentEditable) {
                    return {
                        editable: true,
                        isContentEditable: true,
                        value: String(el.innerText || el.textContent || ''),
                    };
                }
                return { editable: false, isContentEditable: false, value: String(el.innerText || '') };
            }"""
        )
        return (
            bool(info.get("editable")),
            bool(info.get("isContentEditable")),
            str(info.get("value") or ""),
        )

    async def fill(self, target: str, text: str, submit: bool = False) -> Dict[str, Any]:
        """Fill <input>, <textarea>, or [contenteditable='true'] and strictly verify readback."""
        page = await self._ensure_page()
        loc = await self._resolve_locator(page, target, editable_only=True)
        if loc is None:
            return {
                "ok": False,
                "verified": False,
                "verified_value": "",
                "detail": f"Editable target not found: {target!r}",
            }

        url_before = page.url
        try:
            editable, is_ce, _ = await self._read_element_value(loc)
            if not editable:
                return {
                    "ok": False,
                    "verified": False,
                    "verified_value": "",
                    "detail": f"Target {target!r} is disabled or read-only — refusing to falsely report ok.",
                }

            if is_ce:
                await loc.click(timeout=self.action_timeout_ms)
                await loc.evaluate("(el) => { el.focus(); }")
                select_mod = "Meta+a" if platform.system() == "Darwin" else "Control+a"
                await page.keyboard.press(select_mod)
                await page.keyboard.press("Backspace")
                await page.keyboard.insert_text(text)
            else:
                await loc.fill(text, timeout=self.action_timeout_ms)

            _, _, readback = await self._read_element_value(loc)
            expected_norm = text.strip()
            readback_norm = readback.strip()
            landed = expected_norm == readback_norm or (
                is_ce and bool(expected_norm) and expected_norm in readback_norm
            )

            if not landed:
                return {
                    "ok": False,
                    "verified": False,
                    "verified_value": readback,
                    "detail": f"Fill readback verification failed for {target!r}: read back {readback!r}",
                }

            if submit:
                await loc.press("Enter", timeout=self.action_timeout_ms)
                try:
                    await page.wait_for_load_state("domcontentloaded", timeout=2500)
                except Exception:
                    pass
                # Re-validate post-submit URL if navigation occurred
                if page.url and page.url != url_before:
                    await self._validate_destination(page.url)

            return {
                "ok": True,
                "verified": True,
                "verified_value": readback,
                "url": page.url,
                "navigated": page.url != url_before,
                "detail": f"Filled {target!r} (verified readback)" + (" and submitted" if submit else ""),
            }
        except SecurityPolicyError:
            raise
        except Exception as exc:
            return {
                "ok": False,
                "verified": False,
                "verified_value": "",
                "detail": f"Fill failed for {target!r}: {exc}",
            }

    async def close(self) -> None:
        if self._page is not None and not self._owns_browser:
            try:
                await self._page.close()
            except Exception:
                pass
        if self._owns_browser and self._browser is not None:
            try:
                await self._browser.close()
            except Exception:
                pass
        if self._pw is not None:
            try:
                await self._pw.stop()
            except Exception:
                pass
        self._page = None
        self._context = None
        self._browser = None
        self._pw = None
        self.attached_cdp = False

