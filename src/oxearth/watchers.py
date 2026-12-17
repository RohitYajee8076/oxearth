from __future__ import annotations

import asyncio
from dataclasses import dataclass, field
import hashlib
import json
import secrets
from typing import Any, Awaitable, Callable, Dict, List, Optional

from oxearth.lanes.cdp_browser import LiveBrowserLane
from oxearth.schema import utc_now_iso
from oxearth.security.gate import validate_destination_url


def generate_watch_id() -> str:
    return f"watch-{secrets.token_hex(4)}"


@dataclass
class AmbientWatcher:
    """Zero-token local change watcher for macOS screen frames or live CDP DOM pages."""

    watch_id: str
    name: str
    source: str = "frame"  # "frame" | "cdp"
    condition: str = ""
    target_app: str = ""
    url: str = ""
    interval_s: float = 2.0
    auto_action: Optional[str] = None
    active: bool = True
    checks: int = 0
    triggers: int = 0
    llm_calls: int = 0
    last_hash: str = ""
    last_change: Optional[str] = None
    last_excerpt: str = ""
    created_at: str = field(default_factory=utc_now_iso)
    _navigated: bool = field(default=False, init=False)

    def to_dict(self) -> Dict[str, Any]:
        state = "triggered" if self.triggers > 0 else ("watching" if self.active else "stopped")
        return {
            "watch_id": self.watch_id,
            "name": self.name,
            "label": self.name,
            "condition": self.condition,
            "source": self.source,
            "target_app": self.target_app,
            "url": self.url,
            "interval_s": self.interval_s,
            "auto_action": self.auto_action,
            "active": self.active,
            "state": state,
            "checks": self.checks,
            "triggers": self.triggers,
            "llm_calls": self.llm_calls,
            "last_change": self.last_change,
            "last_excerpt": self.last_excerpt,
            "created_at": self.created_at,
        }


def compute_frame_signature(frame: Dict[str, Any]) -> str:
    elements = frame.get("elements") or []
    compact_els = [
        (str(e.get("role") or ""), str(e.get("name") or e.get("title") or "")[:60])
        for e in elements[:40]
        if isinstance(e, dict)
    ]
    payload = {
        "frame_hash": str(frame.get("frame_hash") or ""),
        "front_app": str(frame.get("front_app") or ""),
        "window_title": str(frame.get("window_title") or ""),
        "active_url": str(frame.get("active_url") or ""),
        "elements": compact_els,
    }
    return hashlib.sha256(json.dumps(payload, sort_keys=True, ensure_ascii=False).encode("utf-8")).hexdigest()[:16]


def _frame_searchable_text(frame: Dict[str, Any]) -> str:
    parts = [
        str(frame.get("front_app") or ""),
        str(frame.get("window_title") or ""),
        str(frame.get("active_url") or ""),
    ]
    for el in (frame.get("elements") or [])[:50]:
        if isinstance(el, dict):
            lbl = str(el.get("name") or el.get("title") or "").strip()
            if lbl:
                parts.append(lbl)
    return " | ".join(p for p in parts if p)[:1200]


class WatcherManager:
    """Ambient screen & live CDP DOM watcher manager — uses 0 LLM tokens while unchanged."""

    def __init__(
        self,
        on_trigger: Optional[Callable[[AmbientWatcher, Dict[str, Any]], Awaitable[None]]] = None,
        on_update: Optional[Callable[[List[Dict[str, Any]]], Awaitable[None]]] = None,
        decider: Optional[Any] = None,
        browser_factory: Optional[Callable[[], Any]] = None,
        allow_loopback: bool = False,
    ):
        self.on_trigger = on_trigger
        self.on_update = on_update
        self.decider = decider
        self.browser_factory = browser_factory
        self.allow_loopback = allow_loopback
        self._watchers: Dict[str, AmbientWatcher] = {}
        self._poll_tasks: Dict[str, asyncio.Task] = {}

    def list_watchers(self) -> List[Dict[str, Any]]:
        return [w.to_dict() for w in self._watchers.values()]

    def get_watcher(self, watch_id: str) -> Optional[AmbientWatcher]:
        return self._watchers.get(watch_id)

    async def _notify_update(self) -> None:
        if self.on_update is not None:
            try:
                await self.on_update(self.list_watchers())
            except Exception:
                pass

    def start_watch(
        self,
        name: str,
        source: str = "frame",
        condition: str = "",
        url: str = "",
        interval_s: float = 2.0,
        auto_action: Optional[str] = None,
        watch_id: Optional[str] = None,
        target_app: str = "",
        start_polling: bool = True,
    ) -> AmbientWatcher:
        raw_src = (source or "frame").strip().lower()
        if raw_src in ("cdp", "browser", "web", "url", "dom"):
            src = "cdp"
        else:
            src = "frame"
        if src == "cdp":
            if not url:
                raise ValueError("CDP watcher requires a non-empty http(s) url.")
            validate_destination_url(url, allow_loopback=self.allow_loopback, strict_dns=True)

        wid = watch_id if (watch_id and watch_id not in self._watchers) else generate_watch_id()
        watcher = AmbientWatcher(
            watch_id=wid,
            name=(name or wid).strip(),
            source=src,
            condition=(condition or "").strip(),
            target_app=(target_app or "").strip(),
            url=(url or "").strip(),
            interval_s=max(0.1, float(interval_s or 2.0)),
            auto_action=(auto_action.strip() if isinstance(auto_action, str) and auto_action.strip() else None),
            active=True,
        )
        self._watchers[wid] = watcher

        if src == "cdp" and start_polling:
            try:
                loop = asyncio.get_running_loop()
                self._poll_tasks[wid] = loop.create_task(self._poll_cdp_loop(wid))
            except RuntimeError:
                pass

        return watcher

    async def stop_watch(self, watch_id: Optional[str] = None, stop_all: bool = False) -> List[str]:
        if watch_id:
            targets = [watch_id]
        elif stop_all:
            targets = list(self._watchers.keys())
        else:
            return []
        stopped: List[str] = []
        for wid in targets:
            if not wid:
                continue
            w = self._watchers.pop(wid, None)
            if w is not None:
                w.active = False
                stopped.append(wid)
            t = self._poll_tasks.pop(wid, None)
            if t is not None and not t.done():
                t.cancel()
                try:
                    await t
                except (asyncio.CancelledError, Exception):
                    pass
        if stopped:
            await self._notify_update()
        return stopped

    async def _evaluate_change(
        self,
        watcher: AmbientWatcher,
        before_excerpt: str,
        after_excerpt: str,
        change_payload: Dict[str, Any],
    ) -> bool:
        """Evaluate whether a REAL visual/DOM hash change satisfies the watcher condition."""
        cond = watcher.condition.strip()
        if not cond:
            return True

        # Fast deterministic substring check first (0 LLM tokens)
        if cond.lower() in after_excerpt.lower():
            return True

        # Semantic check via FastDecider ONLY when real visual/DOM change occurred
        if self.decider is not None:
            watcher.llm_calls += 1
            try:
                triggered, reason = await self.decider.check_watch_triggered(
                    condition=cond,
                    before_excerpt=before_excerpt,
                    after_excerpt=after_excerpt,
                )
                change_payload["decider_reason"] = reason
                return bool(triggered)
            except Exception:
                # Strict fail-closed: never false-trigger on decider failure
                return False

        return False

    async def on_frame_update(self, frame: Dict[str, Any]) -> List[str]:
        """Process incoming macOS frame.update — costs 0 LLM tokens while visual/AX hash is unchanged."""
        if not isinstance(frame, dict) or frame.get("secure_field_held"):
            return []

        sig = compute_frame_signature(frame)
        excerpt = _frame_searchable_text(frame)
        triggered_ids: List[str] = []
        dirty = frame.get("dirty_rect")
        visually_changed = (
            isinstance(dirty, dict)
            and isinstance(dirty.get("w"), (int, float))
            and isinstance(dirty.get("h"), (int, float))
            and dirty["w"] > 0
            and dirty["h"] > 0
        )

        front_app_low = str(frame.get("front_app") or "").strip().lower()
        for watcher in list(self._watchers.values()):
            if not watcher.active or watcher.source != "frame":
                continue
            if watcher.target_app and front_app_low and watcher.target_app.lower() not in front_app_low:
                continue
            watcher.checks += 1
            if not watcher.last_hash:
                watcher.last_hash = sig
                watcher.last_excerpt = excerpt
                continue
            if sig == watcher.last_hash and not visually_changed:
                # Unchanged frame: strictly 0 LLM tokens!
                continue

            prev_excerpt = watcher.last_excerpt
            watcher.last_hash = sig
            watcher.last_excerpt = excerpt
            change_payload: Dict[str, Any] = {
                "source": "frame",
                "front_app": str(frame.get("front_app") or ""),
                "window_title": str(frame.get("window_title") or ""),
                "active_url": str(frame.get("active_url") or ""),
                "signature": sig,
                "excerpt": excerpt[:400],
            }
            triggered = await self._evaluate_change(watcher, prev_excerpt, excerpt, change_payload)
            if not watcher.active or watcher.watch_id not in self._watchers:
                continue
            if triggered:
                watcher.triggers += 1
                watcher.last_change = utc_now_iso()
                triggered_ids.append(watcher.watch_id)
                if self.on_trigger is not None:
                    await self.on_trigger(watcher, change_payload)
                await self._notify_update()

        return triggered_ids

    async def check_cdp_once(self, watch_id: str, lane: Any, navigate: bool = False) -> bool:
        """Perform a single live CDP DOM hash check — 0 LLM tokens when DOM hash is unchanged."""
        watcher = self._watchers.get(watch_id)
        if watcher is None or not watcher.active or watcher.source != "cdp":
            return False

        if navigate and watcher.url:
            watcher._navigated = (await lane.goto(watcher.url)).get("ok") is True
            if not watcher._navigated:
                return False

        snap = await lane.read_dom()
        dom_hash = str(snap.get("dom_hash") or "")
        excerpt = f"{snap.get('title', '')} | {snap.get('url', '')} | {snap.get('excerpt', '')}"[:1200]
        watcher.checks += 1

        if not watcher.last_hash:
            watcher.last_hash = dom_hash
            watcher.last_excerpt = excerpt
            return False

        if dom_hash == watcher.last_hash:
            # Unchanged DOM: strictly 0 LLM tokens!
            return False

        prev_excerpt = watcher.last_excerpt
        watcher.last_hash = dom_hash
        watcher.last_excerpt = excerpt
        change_payload: Dict[str, Any] = {
            "source": "cdp",
            "url": str(snap.get("url") or watcher.url),
            "title": str(snap.get("title") or ""),
            "dom_hash": dom_hash,
            "excerpt": excerpt[:400],
        }
        triggered = await self._evaluate_change(watcher, prev_excerpt, excerpt, change_payload)
        if not watcher.active or watch_id not in self._watchers:
            return False
        if triggered:
            watcher.triggers += 1
            watcher.last_change = utc_now_iso()
            if self.on_trigger is not None:
                await self.on_trigger(watcher, change_payload)
            await self._notify_update()
            return True
        return False

    async def _poll_cdp_loop(self, watch_id: str) -> None:
        watcher = self._watchers.get(watch_id)
        if watcher is None:
            return
        lane = (
            self.browser_factory()
            if self.browser_factory is not None
            else LiveBrowserLane(headless=True, allow_loopback=self.allow_loopback)
        )
        try:
            while watcher.active:
                try:
                    await self.check_cdp_once(watch_id, lane, navigate=not watcher._navigated)
                except asyncio.CancelledError:
                    raise
                except Exception:
                    watcher._navigated = False
                await asyncio.sleep(watcher.interval_s)
        finally:
            try:
                await lane.close()
            except Exception:
                pass
