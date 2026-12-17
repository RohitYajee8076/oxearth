from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
import re
from typing import Any, Dict, List, Optional
import yaml


_VAR_RE = re.compile(r"\{\{\s*([a-zA-Z_][a-zA-Z0-9_]*)\s*\}\}")


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def render_template(value: Optional[Any], variables: Optional[Dict[str, str]] = None) -> Optional[str]:
    if value is None:
        return None
    text = str(value)
    if not variables:
        return text

    def _replace(match: re.Match) -> str:
        key = match.group(1)
        return str(variables[key]) if key in variables else match.group(0)

    return _VAR_RE.sub(_replace, text)


@dataclass
class Target:
    """Semantic target for browser DOM or OS Accessibility elements (never brittle x/y pixels)."""

    role: Optional[str] = None
    name: Optional[str] = None
    label: Optional[str] = None
    placeholder: Optional[str] = None
    text: Optional[str] = None
    css: Optional[str] = None
    test_id: Optional[str] = None
    app: Optional[str] = None
    control_type: Optional[str] = None

    def to_dict(self) -> Dict[str, Any]:
        out: Dict[str, Any] = {}
        for key in (
            "role",
            "name",
            "label",
            "placeholder",
            "text",
            "css",
            "test_id",
            "app",
            "control_type",
        ):
            val = getattr(self, key)
            if val is not None and val != "":
                out[key] = val
        return out

    @classmethod
    def from_dict(cls, data: Optional[Dict[str, Any]]) -> Optional["Target"]:
        if not data or not isinstance(data, dict):
            return None
        def _s(k: str) -> Optional[str]:
            v = data.get(k)
            return None if v is None or v == "" else str(v)

        t = cls(
            role=_s("role"),
            name=_s("name"),
            label=_s("label"),
            placeholder=_s("placeholder"),
            text=_s("text"),
            css=_s("css"),
            test_id=_s("test_id"),
            app=_s("app"),
            control_type=_s("control_type"),
        )
        return t if t.to_dict() else None

    def render(self, variables: Optional[Dict[str, str]]) -> "Target":
        if not variables:
            return self
        return Target(
            role=render_template(self.role, variables),
            name=render_template(self.name, variables),
            label=render_template(self.label, variables),
            placeholder=render_template(self.placeholder, variables),
            text=render_template(self.text, variables),
            css=render_template(self.css, variables),
            test_id=render_template(self.test_id, variables),
            app=render_template(self.app, variables),
            control_type=render_template(self.control_type, variables),
        )

    def summary(self) -> str:
        parts = []
        for key in ("app", "role", "control_type", "name", "label", "placeholder", "text", "test_id", "css"):
            val = getattr(self, key)
            if val:
                parts.append(f"{key}={val!r}")
        return ", ".join(parts) if parts else "<none>"


@dataclass
class Postcondition:
    """Observable outcome verified after dispatch (distinguishes verified vs failed vs unknown)."""

    origin: Optional[str] = None
    path_prefix: Optional[str] = None
    status_contains: Optional[str] = None
    status_changed: bool = False
    value_equals: Optional[str] = None

    def to_dict(self) -> Dict[str, Any]:
        out: Dict[str, Any] = {}
        if self.origin:
            out["origin"] = self.origin
        if self.path_prefix:
            out["path_prefix"] = self.path_prefix
        if self.status_contains:
            out["status_contains"] = self.status_contains
        if self.status_changed:
            out["status_changed"] = True
        if self.value_equals is not None:
            out["value_equals"] = self.value_equals
        return out

    @classmethod
    def from_dict(cls, data: Optional[Dict[str, Any]]) -> Optional["Postcondition"]:
        if not data or not isinstance(data, dict):
            return None
        val_eq = data.get("value_equals")
        return cls(
            origin=str(data["origin"]) if data.get("origin") else None,
            path_prefix=str(data["path_prefix"]) if data.get("path_prefix") else None,
            status_contains=str(data["status_contains"]) if data.get("status_contains") else None,
            status_changed=bool(data.get("status_changed", False)),
            value_equals=None if val_eq is None else str(val_eq),
        )

    def render(self, variables: Optional[Dict[str, str]]) -> "Postcondition":
        if not variables:
            return self
        return Postcondition(
            origin=render_template(self.origin, variables),
            path_prefix=render_template(self.path_prefix, variables),
            status_contains=render_template(self.status_contains, variables),
            status_changed=self.status_changed,
            value_equals=render_template(self.value_equals, variables),
        )


@dataclass
class FlowStep:
    id: str
    lane: str  # "browser" | "desktop"
    action: str  # goto, click, fill, select, scroll, press, wait, extract, open_app, hotkey, desktop_click, desktop_type
    intent: str
    target: Optional[Target] = None
    value: Optional[str] = None
    postcondition: Optional[Postcondition] = None
    idempotent: bool = True
    risk: str = "low"
    confirm: bool = False
    healed_count: int = 0

    def to_dict(self) -> Dict[str, Any]:
        data: Dict[str, Any] = {
            "id": self.id,
            "lane": self.lane,
            "action": self.action,
            "intent": self.intent,
        }
        if self.target:
            t_dict = self.target.to_dict()
            if t_dict:
                data["target"] = t_dict
        if self.value is not None:
            data["value"] = self.value
        if self.postcondition:
            p_dict = self.postcondition.to_dict()
            if p_dict:
                data["postcondition"] = p_dict
        if not self.idempotent:
            data["idempotent"] = False
        data["risk"] = self.risk
        if self.confirm:
            data["confirm"] = True
        if self.healed_count > 0:
            data["healed_count"] = self.healed_count
        return data

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "FlowStep":
        raw_val = data.get("value")
        return cls(
            id=str(data["id"]),
            lane=str(data.get("lane", "browser")),
            action=str(data["action"]),
            intent=str(data.get("intent", "")),
            target=Target.from_dict(data.get("target")),
            value=None if raw_val is None else str(raw_val),
            postcondition=Postcondition.from_dict(data.get("postcondition")),
            idempotent=bool(data.get("idempotent", True)),
            risk=str(data.get("risk", "low")),
            confirm=bool(data.get("confirm", False)),
            healed_count=int(data.get("healed_count", 0)),
        )


@dataclass
class Flow:
    name: str
    description: str
    source_prompt: str
    steps: List[FlowStep] = field(default_factory=list)
    version: int = 1
    completed: bool = True
    start_url: Optional[str] = None
    allowed_origins: List[str] = field(default_factory=list)
    inputs: Dict[str, str] = field(default_factory=dict)
    created_at: str = field(default_factory=utc_now_iso)
    updated_at: str = field(default_factory=utc_now_iso)
    stats: Dict[str, Any] = field(default_factory=dict)
    heal_history: List[Dict[str, Any]] = field(default_factory=list)

    def to_dict(self) -> Dict[str, Any]:
        data: Dict[str, Any] = {
            "version": self.version,
            "name": self.name,
            "completed": self.completed,
            "description": self.description,
            "source_prompt": self.source_prompt,
        }
        if self.start_url:
            data["start_url"] = self.start_url
        if self.allowed_origins:
            data["allowed_origins"] = list(self.allowed_origins)
        if self.inputs:
            data["inputs"] = dict(self.inputs)
        data["created_at"] = self.created_at
        data["updated_at"] = self.updated_at
        if self.stats:
            data["stats"] = dict(self.stats)
        if self.heal_history:
            data["heal_history"] = list(self.heal_history)
        data["steps"] = [s.to_dict() for s in self.steps]
        return data

    def to_yaml(self) -> str:
        return yaml.safe_dump(
            self.to_dict(),
            sort_keys=False,
            allow_unicode=True,
            default_flow_style=False,
        )

    def save(self, path: Path) -> Path:
        self.updated_at = utc_now_iso()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(self.to_yaml(), encoding="utf-8")
        return path

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "Flow":
        return cls(
            version=int(data.get("version", 1)),
            name=str(data["name"]),
            completed=bool(data.get("completed", True)),
            description=str(data.get("description", "")),
            source_prompt=str(data.get("source_prompt", "")),
            start_url=str(data["start_url"]) if data.get("start_url") else None,
            allowed_origins=[str(x) for x in data.get("allowed_origins", [])],
            inputs={str(k): str(v) for k, v in dict(data.get("inputs", {})).items()},
            created_at=str(data.get("created_at", utc_now_iso())),
            updated_at=str(data.get("updated_at", utc_now_iso())),
            stats=dict(data.get("stats", {})),
            heal_history=list(data.get("heal_history", [])),
            steps=[FlowStep.from_dict(s) for s in data.get("steps", [])],
        )

    @classmethod
    def loads(cls, yaml_text: str) -> "Flow":
        raw = yaml.safe_load(yaml_text)
        if not isinstance(raw, dict):
            raise ValueError("Invalid .oxflow.yaml content: expected YAML mapping")
        return cls.from_dict(raw)

    @classmethod
    def load(cls, path: Path) -> "Flow":
        return cls.loads(path.read_text(encoding="utf-8"))
