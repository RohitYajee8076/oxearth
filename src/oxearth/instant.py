from __future__ import annotations

from dataclasses import dataclass
from typing import Dict, List, Optional, Tuple

from oxearth.grammar import normalize_key_combo


@dataclass
class InstantAction:
    command: str
    args: Dict[str, object]
    intent: str
    requires_confirm: bool = False
    reason: str = "Direct user instant command"


def match_instant_command(
    raw_text: str,
    last_scroll: Optional[Tuple[int, int]] = None,
) -> Optional[List[InstantAction]]:
    """Match only explicit OS input primitives; let the planner handle intentions."""
    if "\n" in raw_text or "\r" in raw_text:
        return None
    text = " ".join(raw_text.casefold().split())
    if text in {"scroll again", "a little more"} and last_scroll is not None:
        dx, dy = last_scroll
        if text == "a little more":
            dx = (abs(dx) // 2 or 1) * (1 if dx > 0 else -1) if dx else 0
            dy = (abs(dy) // 2 or 1) * (1 if dy > 0 else -1) if dy else 0
        return [InstantAction("scroll", {"dx": dx, "dy": dy}, "Repeat last scroll")]
    words = text.split()
    if len(words) >= 2 and words[0] == "scroll":
        direction = {"up": (0, 1), "down": (0, -1), "left": (1, 0), "right": (-1, 0)}.get(words[1])
        scale = {(): 6, ("a", "bit"): 3}.get(tuple(words[2:]))
        if direction is not None and scale is not None:
            dx, dy = direction
            return [InstantAction("scroll", {"dx": dx * scale, "dy": dy * scale}, f"Scroll {words[1]}")]
    combo = {"copy": "cmd+c", "paste": "cmd+v", "undo": "cmd+z"}.get(text)
    if len(words) == 2 and words[0] == "press":
        combo = normalize_key_combo(words[1])
    if combo:
        return [InstantAction("press_key", {"combo": combo}, f"Press {combo}", combo in {"cmd+q", "cmd+w"})]
    return None
