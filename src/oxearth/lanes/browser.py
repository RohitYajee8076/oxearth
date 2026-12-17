from __future__ import annotations

import hashlib
import json
import platform
from typing import Any, Dict, List, Optional
from urllib.parse import urljoin, urlparse

from playwright.sync_api import Browser, BrowserContext, Locator, Page, Playwright, sync_playwright

from oxearth.schema import FlowStep, Postcondition, Target
from oxearth.security.gate import SecurityPolicyError, canonical_origin, validate_destination_url


class TargetNotFoundError(RuntimeError):
    """Raised when a semantic target no longer matches on the live UI (triggers Self-Heal)."""


_SNAPSHOT_JS = """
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
    if (el.closest('[data-oxearth-overlay]')) return false;
    const rect = el.getBoundingClientRect();
    const style = window.getComputedStyle(el);
    return rect.width > 0 && rect.height > 0 && style.visibility !== 'hidden' && style.display !== 'none';
  };

  const inferRole = (el) => {
    const explicit = el.getAttribute('role');
    if (explicit) return explicit;
    const tag = el.tagName.toLowerCase();
    if (tag === 'button') return 'button';
    if (tag === 'a' && el.hasAttribute('href')) return 'link';
    if (tag === 'textarea') return 'textbox';
    if (tag === 'select') return 'combobox';
    if (tag === 'input') {
      const t = (el.getAttribute('type') || 'text').toLowerCase();
      if (['button', 'submit', 'reset'].includes(t)) return 'button';
      if (t === 'checkbox') return 'checkbox';
      if (t === 'radio') return 'radio';
      return 'textbox';
    }
    return tag;
  };

  const selector = 'button, a[href], input, textarea, select, [role="button"], [role="link"], [role="textbox"], [role="tab"], [role="menuitem"]';
  const nodes = Array.from(document.querySelectorAll(selector)).filter(isVisible);
  let maskedSecretCount = 0;
  const elements = [];

  for (const el of nodes.slice(0, 60)) {
    if (isSecretField(el)) {
      maskedSecretCount += 1;
      continue;
    }
    const role = inferRole(el);
    const tag = el.tagName.toLowerCase();
    const isInputLike = tag === 'input' || tag === 'textarea' || tag === 'select' || el.isContentEditable;
    const label = getLabel(el);
    const placeholder = el.getAttribute('placeholder') || '';
    const testId = el.getAttribute('data-testid') || '';
    // Never export typed input .value into LLM snapshots; use accessible labels only
    const text = isInputLike ? '' : (el.innerText || '').trim().slice(0, 80);
    const name = isInputLike
      ? (el.getAttribute('aria-label') || label || placeholder || '').trim()
      : (el.getAttribute('aria-label') || text || label || placeholder || '').trim();
    let css = tag;
    if (el.id) css = `#${CSS.escape(el.id)}`;
    else if (testId) css = `[data-testid="${CSS.escape(testId)}"]`;
    elements.push({
      role,
      name: name || null,
      label: label || null,
      placeholder: placeholder || null,
      text: text || null,
      test_id: testId || null,
      css,
    });
  }

  const statusNode = document.querySelector('[role="status"], [data-oxearth-status], .status-banner');
  const statusText = statusNode ? (statusNode.innerText || '').trim().slice(0, 200) : '';
  const headings = Array.from(document.querySelectorAll('h1, h2, h3'))
    .filter(isVisible)
    .slice(0, 8)
    .map((h) => (h.innerText || '').trim())
    .filter(Boolean);
  const visibleText = (document.body ? document.body.innerText : '').replace(/\\s+/g, ' ').trim().slice(0, 1200);

  return {
    url: window.location.href,
    title: document.title,
    headings,
    status_text: statusText,
    visible_text: visibleText,
    masked_secret_fields: maskedSecretCount,
    elements,
  };
}
"""

_OVERLAY_JS = """
({ rect, label, color }) => {
  const existing = document.getElementById('__oxearth_overlay__');
  if (existing) existing.remove();
  const root = document.createElement('div');
  root.id = '__oxearth_overlay__';
  root.setAttribute('data-oxearth-overlay', '1');
  root.style.cssText = 'position:fixed;inset:0;pointer-events:none;z-index:2147483647;';

  if (rect) {
    const box = document.createElement('div');
    box.style.cssText = `position:fixed;left:${rect.x - 4}px;top:${rect.y - 4}px;width:${rect.width + 8}px;height:${rect.height + 8}px;border:2.5px solid ${color};border-radius:10px;box-shadow:0 0 0 4px ${color}33, 0 8px 24px ${color}55;transition:all .15s ease;`;
    root.appendChild(box);

    const pill = document.createElement('div');
    pill.textContent = label;
    const topPos = Math.max(8, rect.y - 34);
    pill.style.cssText = `position:fixed;left:${Math.max(8, rect.x)}px;top:${topPos}px;background:${color};color:#081016;font:700 12px/1 -apple-system,BlinkMacSystemFont,Segoe UI,sans-serif;padding:6px 10px;border-radius:999px;box-shadow:0 6px 18px rgba(0,0,0,.38);white-space:nowrap;`;
    root.appendChild(pill);
  }
  document.documentElement.appendChild(root);
  window.clearTimeout(window.__oxearth_overlay_timer__);
  window.__oxearth_overlay_timer__ = window.setTimeout(() => {
    const node = document.getElementById('__oxearth_overlay__');
    if (node) node.remove();
  }, 1100);
}
"""


class BrowserLane:
    """Fast Browser DOM lane via Playwright + Chrome/Edge or CDP with secret-field masking & postconditions."""

    def __init__(
        self,
        headless: bool = False,
        cdp_url: Optional[str] = None,
        action_timeout_ms: int = 1800,
        visual: Optional[bool] = None,
        visual_delay_ms: int = 0,
        allowed_origins: Optional[List[str]] = None,
        blocked_origins: Optional[List[str]] = None,
        allow_loopback: bool = False,
        allow_private_network: bool = False,
    ):
        self.headless = headless
        self.cdp_url = cdp_url
        self.action_timeout_ms = action_timeout_ms
        self.visual = (not headless) if visual is None else visual
        self.visual_delay_ms = visual_delay_ms
        self.allowed_origins = list(allowed_origins or [])
        self.blocked_origins = list(blocked_origins or [])
        self.allow_loopback = allow_loopback
        self.allow_private_network = allow_private_network
        self._pw: Optional[Playwright] = None
        self._browser: Optional[Browser] = None
        self._context: Optional[BrowserContext] = None
        self._page: Optional[Page] = None
        self._owns_browser = False

    def _install_network_guard(self, context: BrowserContext) -> None:
        """Intercept every navigation, subresource, and HTTP 3xx redirect hop before Chromium connects."""
        def _route_handler(route: Any) -> None:
            req_url = route.request.url
            if req_url in ("about:blank", "about:srcdoc"):
                route.continue_()
                return
            try:
                validate_destination_url(
                    req_url,
                    allowed_origins=self.allowed_origins or None,
                    blocked_origins=self.blocked_origins or None,
                    allow_loopback=self.allow_loopback,
                    allow_private_network=self.allow_private_network,
                )
            except SecurityPolicyError:
                route.abort("blockedbyclient")
                return

            # Fetch with max_redirects=0 so EVERY 3xx Location hop is validated before connecting!
            current_url = req_url
            method = route.request.method
            try:
                for _hop in range(6):
                    fetch_kwargs: Dict[str, Any] = {"max_redirects": 0}
                    if current_url != req_url:
                        fetch_kwargs["url"] = current_url
                        fetch_kwargs["method"] = method
                    resp = route.fetch(**fetch_kwargs)
                    try:
                        if resp.status in (301, 302, 303, 307, 308):
                            loc = resp.headers.get("location") or resp.headers.get("Location")
                            if loc:
                                next_url = urljoin(current_url, loc)
                                try:
                                    validate_destination_url(
                                        next_url,
                                        allowed_origins=self.allowed_origins or None,
                                        blocked_origins=self.blocked_origins or None,
                                        allow_loopback=self.allow_loopback,
                                        allow_private_network=self.allow_private_network,
                                    )
                                except SecurityPolicyError:
                                    route.abort("blockedbyclient")
                                    return
                                if resp.status == 303 or (resp.status in (301, 302) and method.upper() == "POST"):
                                    method = "GET"
                                current_url = next_url
                                continue
                        route.fulfill(response=resp)
                        return
                    finally:
                        resp.dispose()
                route.abort("toomanyredirects")
            except Exception:
                route.abort("failed")

        context.route("**/*", _route_handler)

    def start(self) -> None:
        if self._page is not None:
            return
        try:
            self._pw = sync_playwright().start()
            if self.cdp_url:
                self._browser = self._pw.chromium.connect_over_cdp(self.cdp_url)
                self._owns_browser = False
                self._context = (
                    self._browser.contexts[0] if self._browser.contexts else self._browser.new_context()
                )
                self._install_network_guard(self._context)
                self._page = self._context.pages[0] if self._context.pages else self._context.new_page()
                return

            self._owns_browser = True
            self._browser = self._launch_browser(self._pw)
            self._context = self._browser.new_context(viewport={"width": 1280, "height": 820})
            self._install_network_guard(self._context)
            self._page = self._context.new_page()
        except Exception:
            self.close()
            raise

    def _launch_browser(self, pw: Playwright) -> Browser:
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
                return pw.chromium.launch(**kwargs)
            except Exception as exc:
                last_err = exc
        raise RuntimeError(
            f"Could not launch Chrome/Edge/Chromium: {last_err}. Install Google Chrome or run `playwright install chromium`."
        )

    @property
    def page(self) -> Page:
        if self._page is None:
            self.start()
        assert self._page is not None
        return self._page

    def close(self) -> None:
        if self._owns_browser and self._browser is not None:
            try:
                self._browser.close()
            except Exception:
                pass
        if self._pw is not None:
            try:
                self._pw.stop()
            except Exception:
                pass
        self._page = None
        self._context = None
        self._browser = None
        self._pw = None

    def current_origin(self) -> str:
        url = self.page.url or ""
        if url.startswith(("http://", "https://")):
            return canonical_origin(url)
        return ""

    def snapshot(self) -> Dict[str, Any]:
        snap = self.page.evaluate(_SNAPSHOT_JS)
        frame_bytes = json.dumps(
            {
                "url": snap.get("url"),
                "title": snap.get("title"),
                "elements": snap.get("elements"),
            },
            sort_keys=True,
            ensure_ascii=False,
        ).encode("utf-8")
        snap["frame_hash"] = hashlib.sha256(frame_bytes).hexdigest()[:24]
        snap["_meta"] = {
            "provenance": {"untrusted_content": True, "source": "browser_dom"},
        }
        return snap

    def _highlight(self, loc: Locator, badge_mode: str, action: str) -> None:
        if not self.visual:
            return
        palette = {
            "ai": ("OxEarth · AI Compile", "#38bdf8"),
            "replay": ("OxEarth · $0 Replay", "#26a69a"),
            "healed": ("OxEarth · Self-Healed", "#e8a838"),
        }
        prefix, color = palette.get(badge_mode, ("OxEarth", "#26a69a"))
        try:
            rect = loc.bounding_box(timeout=300)
            if rect:
                self.page.evaluate(
                    _OVERLAY_JS,
                    {"rect": rect, "label": f"{prefix} ({action})", "color": color},
                )
                if self.visual_delay_ms > 0:
                    self.page.wait_for_timeout(self.visual_delay_ms)
        except Exception:
            pass

    def _resolve_locator(self, target: Target) -> Locator:
        page = self.page
        candidates: List[Locator] = []
        if target.role and target.name:
            candidates.append(page.get_by_role(target.role, name=target.name, exact=True))
        if target.label:
            candidates.append(page.get_by_label(target.label, exact=True))
        if target.placeholder:
            candidates.append(page.get_by_placeholder(target.placeholder, exact=True))
        if target.test_id:
            candidates.append(page.get_by_test_id(target.test_id))
        if target.text:
            candidates.append(page.get_by_text(target.text, exact=True))
        if target.css:
            candidates.append(page.locator(target.css))

        if not candidates:
            raise TargetNotFoundError("Step has no usable semantic selector.")

        for loc in candidates:
            try:
                if loc.count() > 0 and loc.first.is_visible():
                    return loc.first
            except Exception:
                continue

        primary = candidates[0].first
        try:
            primary.wait_for(state="visible", timeout=self.action_timeout_ms)
            return primary
        except Exception as exc:
            raise TargetNotFoundError(f"Element not found for {target.summary()} ({exc})") from exc

    def _verify_post_navigation_origin(self) -> None:
        url = self.page.url or ""
        if not url or url == "about:blank":
            return
        validate_destination_url(
            url,
            allowed_origins=self.allowed_origins or None,
            blocked_origins=self.blocked_origins or None,
            allow_loopback=self.allow_loopback,
            allow_private_network=self.allow_private_network,
        )

    def execute_step(self, step: FlowStep, badge_mode: str = "replay") -> str:
        action = step.action
        page = self.page

        if action == "goto":
            if not step.value:
                raise SecurityPolicyError("goto requires a URL in value.")
            validate_destination_url(
                step.value,
                allowed_origins=self.allowed_origins or None,
                blocked_origins=self.blocked_origins or None,
                allow_loopback=self.allow_loopback,
                allow_private_network=self.allow_private_network,
            )
            page.goto(step.value, wait_until="domcontentloaded", timeout=15000)
            self._verify_post_navigation_origin()
            return f"Navigated to {page.url}"

        # Enforce origin policy BEFORE any non-goto interaction on current tab (protects --cdp / redirects)
        if self.allowed_origins or self.blocked_origins:
            self._verify_post_navigation_origin()

        if action == "wait":
            ms = min(30000, max(0, int(step.value or "300")))
            page.wait_for_timeout(ms)
            return f"Waited {ms} ms"

        if action == "scroll":
            direction = (step.value or "down").lower()
            delta = -500 if "up" in direction else 500
            page.mouse.wheel(0, delta)
            return f"Scrolled {direction}"

        if action == "press":
            key = step.value or "Enter"
            if step.target:
                loc = self._resolve_locator(step.target)
                self._highlight(loc, badge_mode, f"press {key}")
                loc.press(key, timeout=self.action_timeout_ms)
            else:
                page.keyboard.press(key)
            self._verify_post_navigation_origin()
            return f"Pressed {key}"

        if step.target is None:
            raise TargetNotFoundError(f"Action {action!r} requires a target.")

        loc = self._resolve_locator(step.target)
        self._highlight(loc, badge_mode, action)

        if action == "click":
            loc.click(timeout=self.action_timeout_ms)
            self._verify_post_navigation_origin()
            return f"Clicked {step.target.summary()}"

        if action == "fill":
            text = step.value or ""
            is_pw = loc.evaluate(
                "el => (el.tagName.toLowerCase() === 'input' && (el.type || '').toLowerCase() === 'password') || (el.getAttribute('autocomplete') || '').toLowerCase().includes('password')"
            )
            if is_pw and not step.confirm:
                raise SecurityPolicyError("Refusing unconfirmed fill into password control.")
            loc.fill(text, timeout=self.action_timeout_ms)
            is_ce = bool(loc.evaluate("el => !!el.isContentEditable"))
            actual = (
                loc.inner_text(timeout=self.action_timeout_ms)
                if is_ce
                else loc.input_value(timeout=self.action_timeout_ms)
            )
            if actual != text:
                raise RuntimeError("Post-fill verification mismatch between entered text and control value.")
            # Never echo filled plaintext into logs, SSE streams, or LLM history
            return f"Filled ({len(text)} chars) into {step.target.summary()}"

        if action == "select":
            option = step.value or ""
            loc.select_option(label=option, timeout=self.action_timeout_ms)
            return f"Selected option in {step.target.summary()}"

        if action == "extract":
            content = (loc.inner_text(timeout=self.action_timeout_ms) or "").strip()
            return content

        raise ValueError(f"Unsupported browser action: {action!r}")

    def verify_postcondition(
        self,
        postcondition: Optional[Postcondition],
        pre_snapshot: Dict[str, Any],
        step: Optional[FlowStep] = None,
    ) -> str:
        """Verify observable postcondition: returns 'verified', 'failed', or 'unknown'."""
        if postcondition is None:
            return "verified"
        try:
            post = self.snapshot()
        except Exception:
            return "unknown"

        url = str(post.get("url") or "")
        parsed = urlparse(url)

        if postcondition.origin:
            try:
                if canonical_origin(url) != canonical_origin(postcondition.origin):
                    return "failed"
            except Exception:
                return "failed"

        if postcondition.path_prefix:
            if not parsed.path.startswith(postcondition.path_prefix):
                return "failed"

        post_status = str(post.get("status_text") or "")
        pre_status = str(pre_snapshot.get("status_text") or "")

        if postcondition.status_changed and post_status == pre_status:
            return "failed"

        if postcondition.status_contains:
            if postcondition.status_contains.lower() not in post_status.lower():
                return "failed"

        if postcondition.value_equals is not None:
            if step is None or step.target is None:
                return "unknown"
            try:
                loc = self._resolve_locator(step.target)
                is_ce = bool(loc.evaluate("el => !!el.isContentEditable"))
                actual = (
                    loc.inner_text(timeout=self.action_timeout_ms)
                    if is_ce
                    else loc.input_value(timeout=self.action_timeout_ms)
                )
                if actual != postcondition.value_equals:
                    return "failed"
            except Exception:
                return "unknown"

        return "verified"
