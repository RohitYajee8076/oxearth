from __future__ import annotations

import json
import os
from pathlib import Path
import secrets
import threading
from typing import Any, Dict


ESTIMATED_COST_PER_LLM_CALL_USD = 0.004


class SavingsLedger:
    """Tracks real local time and LLM calls avoided by OxEarth $0 replays (zero telemetry)."""

    _lock = threading.Lock()

    def __init__(self, path: Path = Path("runs/ledger.json")):
        self.path = path

    def load(self) -> Dict[str, Any]:
        with self._lock:
            return self._load_locked()

    def _load_locked(self) -> Dict[str, Any]:
        default = {
            "total_compiles": 0,
            "total_replays": 0,
            "zero_llm_replays": 0,
            "total_heals": 0,
            "llm_calls_made": 0,
            "llm_calls_avoided_est": 0,
            "llm_calls_avoided": 0,
            "time_saved_ms": 0,
            "estimated_usd_saved": 0.0,
        }
        if not self.path.is_file():
            return default
        try:
            loaded = json.loads(self.path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                default.update(loaded)
            return default
        except Exception:
            return default

    def save(self, data: Dict[str, Any]) -> None:
        with self._lock:
            self._save_locked(data)

    def _save_locked(self, data: Dict[str, Any]) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        temp = self.path.with_name(f".{self.path.name}-{secrets.token_hex(8)}.tmp")
        handle = temp.open("x", encoding="utf-8")
        try:
            with handle:
                json.dump(data, handle, indent=2)
            os.replace(temp, self.path)
        finally:
            temp.unlink(missing_ok=True)

    def record_compile(self, llm_calls: int) -> Dict[str, Any]:
        with self._lock:
            data = self._load_locked()
            data["total_compiles"] = int(data.get("total_compiles", 0)) + 1
            data["llm_calls_made"] = int(data.get("llm_calls_made", 0)) + max(0, llm_calls)
            self._save_locked(data)
            return data

    def record_replay(
        self,
        ai_baseline_ms: int,
        ai_baseline_calls: int,
        replay_ms: int,
        llm_calls_used: int,
        healed_count: int,
    ) -> Dict[str, Any]:
        avoided = max(0, ai_baseline_calls - llm_calls_used)
        saved_ms = max(0, ai_baseline_ms - replay_ms)

        with self._lock:
            data = self._load_locked()
            data["total_replays"] = int(data.get("total_replays", 0)) + 1
            if llm_calls_used == 0:
                data["zero_llm_replays"] = int(data.get("zero_llm_replays", 0)) + 1
            data["total_heals"] = int(data.get("total_heals", 0)) + max(0, healed_count)
            data["llm_calls_made"] = int(data.get("llm_calls_made", 0)) + max(0, llm_calls_used)
            new_avoided = int(data.get("llm_calls_avoided_est", data.get("llm_calls_avoided", 0))) + avoided
            data["llm_calls_avoided_est"] = new_avoided
            data["llm_calls_avoided"] = new_avoided
            data["time_saved_ms"] = int(data.get("time_saved_ms", 0)) + saved_ms
            data["estimated_usd_saved"] = round(new_avoided * ESTIMATED_COST_PER_LLM_CALL_USD, 4)
            self._save_locked(data)
            return data
