from __future__ import annotations

import asyncio
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
import json
import os
from pathlib import Path
import platform
import re
import secrets
import stat
import time
from oxearth.security.redactor import SecretRedactor
from typing import Any, AsyncIterator, Awaitable, Callable, Dict, List, Optional

from oxearth.schema import utc_now_iso
from oxearth.security.runtime import RuntimeSecurityError


_ORBIT_ID_RE = re.compile(r"^orbit-[0-9a-f]{8}$")


def generate_orbit_id() -> str:
    return f"orbit-{secrets.token_hex(4)}"


def normalize_orbit_lane(lane: str) -> str:
    raw = (lane or "auto").strip().lower()
    if raw == "parallel_cdp":
        return "cdp"
    if raw == "hybrid":
        return "auto"
    if raw in ("auto", "cdp", "native", "mcp"):
        return raw
    return "auto"


@dataclass
class SixClocks:
    """Six-clock latency telemetry in milliseconds from task receipt."""

    endpoint_ms: Optional[int] = None
    feedback_ms: Optional[int] = None
    pointer_ms: Optional[int] = None
    action_ms: Optional[int] = None
    answer_ms: Optional[int] = None
    done_ms: Optional[int] = None

    def to_dict(self) -> Dict[str, Optional[int]]:
        return {
            "endpoint_ms": self.endpoint_ms,
            "feedback_ms": self.feedback_ms,
            "pointer_ms": self.pointer_ms,
            "action_ms": self.action_ms,
            "answer_ms": self.answer_ms,
            "done_ms": self.done_ms,
        }

    @classmethod
    def from_dict(cls, data: Optional[Dict[str, Any]]) -> "SixClocks":
        if not isinstance(data, dict):
            return cls()
        def _opt_int(k: str) -> Optional[int]:
            v = data.get(k)
            return None if v is None else int(v)
        return cls(
            endpoint_ms=_opt_int("endpoint_ms"),
            feedback_ms=_opt_int("feedback_ms"),
            pointer_ms=_opt_int("pointer_ms"),
            action_ms=_opt_int("action_ms"),
            answer_ms=_opt_int("answer_ms"),
            done_ms=_opt_int("done_ms"),
        )


@dataclass
class OrbitStep:
    index: int
    command: str
    lane: str  # "native" | "cdp" | "mcp"
    intent: str
    elapsed_ms: int = 0
    ok: bool = True
    verified: bool = False
    verified_value: Optional[str] = None
    detail: str = ""

    def to_dict(self) -> Dict[str, Any]:
        return {
            "id": f"step-{self.index}",
            "index": self.index,
            "label": self.intent,
            "intent": self.intent,
            "command": self.command,
            "lane": self.lane,
            "status": "verified" if self.verified else ("done" if self.ok else "failed"),
            "ok": self.ok,
            "verified": self.verified,
            "verified_value": self.verified_value,
            "elapsed_ms": self.elapsed_ms,
            "detail": self.detail,
        }

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "OrbitStep":
        return cls(
            index=int(data.get("index", 0)),
            command=str(data.get("command", "")),
            lane=str(data.get("lane", "native")),
            intent=str(data.get("intent", "")),
            elapsed_ms=int(data.get("elapsed_ms", 0)),
            ok=bool(data.get("ok", True)),
            verified=bool(data.get("verified", False)),
            verified_value=None if data.get("verified_value") is None else str(data.get("verified_value")),
            detail=str(data.get("detail", "")),
        )


@dataclass
class OrbitTask:
    orbit_id: str
    prompt: str
    lane: str = "auto"  # "auto" | "cdp" | "native" | "mcp"
    mode: str = "background"
    status: str = "queued"  # queued|thinking|working|confirm|paused|done|error|cancelled|interrupted
    summary: str = ""
    llm_calls: int = 0
    created_at: str = field(default_factory=utc_now_iso)
    updated_at: str = field(default_factory=utc_now_iso)
    steps: List[OrbitStep] = field(default_factory=list)
    clocks: SixClocks = field(default_factory=SixClocks)
    started_monotonic: float = field(default_factory=time.perf_counter, repr=False)
    title: str = ""
    goal: str = ""

    def __post_init__(self) -> None:
        self.lane = normalize_orbit_lane(self.lane)

    def mark_clock(self, name: str, overwrite: bool = False) -> int:
        elapsed = max(1, int((time.perf_counter() - self.started_monotonic) * 1000))
        if overwrite or getattr(self.clocks, name) is None:
            setattr(self.clocks, name, elapsed)
        return int(getattr(self.clocks, name))

    def to_dict(self) -> Dict[str, Any]:
        elapsed = int(
            self.clocks.done_ms
            or self.clocks.action_ms
            or max(0, int((time.perf_counter() - self.started_monotonic) * 1000))
        )
        return {
            "orbit_id": self.orbit_id,
            "prompt": self.prompt,
            "title": self.title,
            "goal": self.goal,
            "mode": self.mode,
            "lane": self.lane,
            "status": self.status,
            "state": self.status,
            "summary": self.summary,
            "status_text": self.summary,
            "answer": self.summary if self.status == "done" else None,
            "elapsed_ms": elapsed,
            "llm_calls": self.llm_calls,
            "created_at": self.created_at,
            "updated_at": self.updated_at,
            "steps": [s.to_dict() for s in self.steps],
            "clocks": self.clocks.to_dict(),
        }

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "OrbitTask":
        return cls(
            orbit_id=str(data.get("orbit_id") or generate_orbit_id()),
            prompt=str(data.get("prompt", "")),
            lane=normalize_orbit_lane(str(data.get("lane", "auto"))),
            mode=str(data.get("mode", "background")),
            status=str(data.get("status", "done")),
            summary=str(data.get("summary", "")),
            llm_calls=int(data.get("llm_calls", 0)),
            created_at=str(data.get("created_at") or utc_now_iso()),
            updated_at=str(data.get("updated_at") or utc_now_iso()),
            steps=[OrbitStep.from_dict(s) for s in (data.get("steps") or []) if isinstance(s, dict)],
            clocks=SixClocks.from_dict(data.get("clocks")),
            title=str(data.get("title") or ""),
            goal=str(data.get("goal") or data.get("prompt") or ""),
        )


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


class OrbitManager:
    """Concurrent multi-orbit task manager with durable `orbit-<8-hex>` IDs and native-only desktop lock."""

    ACTIVE_STATUSES = {"queued", "thinking", "working", "confirm", "paused"}

    def __init__(
        self,
        state_path: Optional[Path] = None,
        on_update: Optional[Callable[[List[Dict[str, Any]]], Awaitable[None]]] = None,
        max_history: int = 50,
        redactor: Optional[SecretRedactor] = None,
    ):
        self.state_path = (state_path or (Path.home() / ".oxearth" / "orbits.json")).expanduser()
        self.on_update = on_update
        self.max_history = max_history
        self.redactor = redactor or SecretRedactor.from_environment()
        self.desktop_lock = asyncio.Lock()
        self._orbits: Dict[str, OrbitTask] = {}
        self._tasks: Dict[str, asyncio.Task] = {}
        self._cancel_flags: Dict[str, bool] = {}

        _ensure_private_dir(self.state_path.parent)
        self._load_and_reconcile()

    def _load_and_reconcile(self) -> None:
        if not self.state_path.is_file() or self.state_path.is_symlink():
            return
        try:
            raw = json.loads(self.state_path.read_text(encoding="utf-8"))
        except Exception:
            return
        items = raw.get("orbits", []) if isinstance(raw, dict) else []
        if not isinstance(items, list):
            return
        changed = False
        for item in reversed(items):
            if not isinstance(item, dict):
                continue
            safe_item = self.redactor.redact_obj(item)
            orbit = OrbitTask.from_dict(safe_item)
            if not orbit.title:
                orbit.title = self.redactor.redact(" ".join(orbit.goal.split()), max_length=100)
            changed = changed or safe_item != item or "title" not in item or "goal" not in item
            # Reconcile any previously active orbits left over from a prior process exit/restart!
            if orbit.status in self.ACTIVE_STATUSES:
                orbit.status = "interrupted"
                orbit.summary = orbit.summary or "Interrupted by brain restart"
                orbit.updated_at = utc_now_iso()
                changed = True
            self._orbits[orbit.orbit_id] = orbit
        if changed:
            self._persist()
        else:
            self._evict_history()

    def _evict_history(self) -> None:
        terminal = [o for o in self._ordered_orbits() if o.status not in self.ACTIVE_STATUSES]
        active_count = len(self._orbits) - len(terminal)
        history_limit = max(0, self.max_history - active_count)
        for orbit in terminal[history_limit:]:
            self._orbits.pop(orbit.orbit_id, None)
            self._cancel_flags.pop(orbit.orbit_id, None)

    def _persist(self) -> None:
        _ensure_private_dir(self.state_path.parent)
        if self.state_path.is_symlink():
            raise RuntimeSecurityError(f"Refusing to write symlink orbit state: {self.state_path}")
        self._evict_history()
        payload = json.dumps(
            {"version": 2, "orbits": self.list_orbits()},
            indent=2,
            ensure_ascii=False,
        )
        tmp_path = self.state_path.parent / f".orbits-{secrets.token_hex(4)}.tmp"
        fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(payload)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(str(tmp_path), str(self.state_path))
        except Exception:
            try:
                os.unlink(str(tmp_path))
            except OSError:
                pass
            raise

    def _ordered_orbits(self) -> List[OrbitTask]:
        return sorted(reversed(self._orbits.values()), key=lambda o: o.created_at, reverse=True)

    @asynccontextmanager
    async def acquire_desktop(self) -> AsyncIterator[None]:
        """Acquire the shared native foreground OS lock ONLY for native GUI actions (never CDP/MCP)."""
        async with self.desktop_lock:
            yield

    def create_orbit(
        self,
        prompt: str,
        lane: str = "auto",
        mode: str = "background",
        orbit_id: Optional[str] = None,
        *,
        title: Optional[str] = None,
    ) -> OrbitTask:
        oid = (
            orbit_id
            if (orbit_id and _ORBIT_ID_RE.match(orbit_id) and orbit_id not in self._orbits)
            else generate_orbit_id()
        )
        lane = normalize_orbit_lane(lane)
        goal = self.redactor.redact(prompt)
        orbit = OrbitTask(
            orbit_id=oid,
            prompt=prompt,
            lane=lane,
            mode=mode,
            status="queued",
            started_monotonic=time.perf_counter(),
            title=self.redactor.redact(" ".join((title or goal).split()), max_length=100),
            goal=goal,
        )
        self._orbits[oid] = orbit
        self._cancel_flags[oid] = False
        self._persist()
        return orbit

    def is_cancelled(self, orbit_id: str) -> bool:
        return bool(self._cancel_flags.get(orbit_id, False))

    def get_orbit(self, orbit_id: str) -> Optional[OrbitTask]:
        return self._orbits.get(orbit_id)

    def list_orbits(self) -> List[Dict[str, Any]]:
        return [self.redactor.redact_obj(o.to_dict()) for o in self._ordered_orbits()]

    async def _notify(self) -> None:
        if self.on_update is not None:
            try:
                await self.on_update(self.list_orbits())
            except Exception:
                pass

    async def update_status(self, orbit_id: str, status: str, summary: Optional[str] = None) -> None:
        orbit = self._orbits.get(orbit_id)
        if orbit is None:
            return
        orbit.status = status
        if summary is not None:
            orbit.summary = summary
        if status in ("done", "error", "cancelled"):
            orbit.mark_clock("done_ms", overwrite=True)
        orbit.updated_at = utc_now_iso()
        self._persist()
        await self._notify()

    async def record_step(self, orbit_id: str, step: OrbitStep) -> None:
        orbit = self._orbits.get(orbit_id)
        if orbit is None:
            return
        orbit.steps.append(step)
        orbit.mark_clock("action_ms")
        orbit.updated_at = utc_now_iso()
        self._persist()
        await self._notify()

    def spawn_orbit(
        self,
        orbit: OrbitTask,
        runner: Callable[[OrbitTask], Awaitable[None]],
    ) -> asyncio.Task:
        """Run an orbit concurrently alongside any other active orbits."""

        async def _wrapped() -> None:
            try:
                await runner(orbit)
            except asyncio.CancelledError:
                if orbit.status in self.ACTIVE_STATUSES:
                    await self.update_status(orbit.orbit_id, "cancelled", orbit.summary or "Cancelled")
                raise
            finally:
                self._tasks.pop(orbit.orbit_id, None)

        task = asyncio.create_task(_wrapped())
        self._tasks[orbit.orbit_id] = task
        return task

    async def cancel_orbit(self, orbit_id: Optional[str] = None, reason: str = "Stopped by user") -> List[str]:
        targets = [orbit_id] if orbit_id else list(self._tasks.keys())
        cancelled_ids: List[str] = []
        tasks_to_await: List[asyncio.Task] = []
        for oid in targets:
            orbit = self._orbits.get(oid)
            if orbit is None or orbit.status not in self.ACTIVE_STATUSES:
                continue
            self._cancel_flags[oid] = True
            t = self._tasks.get(oid)
            if t is not None and not t.done():
                t.cancel()
                tasks_to_await.append(t)
            orbit.status = "cancelled"
            orbit.summary = reason
            orbit.mark_clock("done_ms", overwrite=True)
            orbit.updated_at = utc_now_iso()
            cancelled_ids.append(oid)
        for t in tasks_to_await:
            try:
                await t
            except (asyncio.CancelledError, Exception):
                pass
        if cancelled_ids:
            self._persist()
            await self._notify()
        return cancelled_ids
