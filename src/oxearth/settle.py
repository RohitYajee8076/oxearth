from __future__ import annotations

import asyncio
from collections import deque
from dataclasses import dataclass
import time
from typing import Any, Deque, Dict, Optional, Tuple


@dataclass(frozen=True)
class FrameMark:
    seq: int
    arrived_mono: float
    frame_hash: str
    front_app: str
    window_title: str
    active_url: str
    has_dirty_rect: bool
    secure_field_held: bool


class FrameSettleRing:
    """OS-agnostic reactive frame-change ring eliminating blind `wait 2000ms` sleeps.

    Every incoming `frame.update` or `action.result.snapshot` pushes a lightweight
    `FrameMark` and wakes any waiting orbit the millisecond screen pixels, active
    window title, front app, or URL actually changes.
    """

    def __init__(self, maxlen: int = 32):
        self._frames: Deque[FrameMark] = deque(maxlen=maxlen)
        self._seq: int = 0
        self._changed_count: int = 0
        self._wait_event: Optional[asyncio.Event] = None
        self._wait_loop: Optional[asyncio.AbstractEventLoop] = None

    @property
    def seq(self) -> int:
        return self._seq

    @property
    def changed_count(self) -> int:
        return self._changed_count

    @property
    def latest(self) -> Optional[FrameMark]:
        return self._frames[-1] if self._frames else None

    def push(self, frame: Dict[str, Any]) -> FrameMark:
        prev = self._frames[-1] if self._frames else None
        self._seq += 1
        fhash = str(frame.get("frame_hash") or "")
        front_app = str(frame.get("front_app") or frame.get("app_name") or "")
        win_title = str(frame.get("window_title") or "")
        active_url = str(frame.get("active_url") or frame.get("url") or "")
        dirty = frame.get("dirty_rect")
        has_dirty = isinstance(dirty, dict) and float(dirty.get("w") or 0) > 0 and float(dirty.get("h") or 0) > 0
        secure = bool(frame.get("secure_field_held"))

        changed = (
            prev is None
            or has_dirty
            or (fhash and fhash != "no-ax" and fhash != prev.frame_hash)
            or (bool(front_app) and front_app != prev.front_app)
            or (bool(win_title) and win_title != prev.window_title)
            or (bool(active_url) and active_url != prev.active_url)
        )
        if changed:
            self._changed_count += 1

        mark = FrameMark(
            seq=self._seq,
            arrived_mono=time.monotonic(),
            frame_hash=fhash,
            front_app=front_app,
            window_title=win_title,
            active_url=active_url,
            has_dirty_rect=has_dirty,
            secure_field_held=secure,
        )
        self._frames.append(mark)
        # Generation-swapped Event wake: never `.clear()` an awaited Event -> zero missed wakeups!
        ev = self._wait_event
        self._wait_event = None
        self._wait_loop = None
        if ev is not None:
            ev.set()
        return mark

    def has_changed_since(
        self,
        since_seq: int,
        pre_hash: Optional[str] = None,
        pre_app: Optional[str] = None,
        pre_title: Optional[str] = None,
        pre_url: Optional[str] = None,
    ) -> bool:
        for m in self._frames:
            if m.seq <= since_seq:
                continue
            if m.secure_field_held:
                return True
            if m.has_dirty_rect:
                return True
            if pre_hash is not None and m.frame_hash and m.frame_hash != "no-ax" and m.frame_hash != pre_hash:
                return True
            if pre_app is not None and m.front_app and m.front_app != pre_app:
                return True
            if pre_title is not None and m.window_title and m.window_title != pre_title:
                return True
            if pre_url is not None and m.active_url and m.active_url != pre_url:
                return True
        return False

    def _get_or_create_event(self) -> asyncio.Event:
        loop = asyncio.get_running_loop()
        if self._wait_event is None or self._wait_loop is not loop:
            self._wait_event = asyncio.Event()
            self._wait_loop = loop
        return self._wait_event

    async def wait_for_change(
        self,
        *,
        since_seq: int,
        pre_hash: Optional[str] = None,
        pre_app: Optional[str] = None,
        pre_title: Optional[str] = None,
        pre_url: Optional[str] = None,
        max_wait_s: float = 1.4,
        min_quiet_s: float = 0.08,
    ) -> Tuple[bool, int]:
        """Wait reactively until the screen shows a change after `since_seq`, bounded by `max_wait_s`.

        Returns `(changed: bool, waited_ms: int)`.
        """
        t0 = time.monotonic()
        bounded_max = max(0.05, min(float(max_wait_s), 3.0))
        deadline = t0 + bounded_max

        while True:
            ev = self._get_or_create_event()
            if self.has_changed_since(since_seq, pre_hash, pre_app, pre_title, pre_url):
                if min_quiet_s > 0:
                    await asyncio.sleep(min(min_quiet_s, max(0.0, deadline - time.monotonic())))
                return True, max(1, int((time.monotonic() - t0) * 1000))

            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            try:
                await asyncio.wait_for(ev.wait(), timeout=remaining)
            except asyncio.TimeoutError:
                break

        changed_final = self.has_changed_since(since_seq, pre_hash, pre_app, pre_title, pre_url)
        return changed_final, max(1, int((time.monotonic() - t0) * 1000))
