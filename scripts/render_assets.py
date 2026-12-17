#!/usr/bin/env python3
"""Render OxEarth's brand and README visuals in the Meridian Instrument Atlas style.

Outputs (written to `assets/`):
    oxearth-logo-light.png / oxearth-logo-dark.png      960x240 @2x, transparent
    oxearth-hero-light.png / oxearth-hero-dark.png      1280x680 @2x
    oxearth-how-it-works.png                            1280x680 @2x
    oxearth-capabilities.png                            1280x680 @2x
    oxearth-privacy-flow.png                            1280x640 @2x
    oxearth-compare.png                                 1280x460 @2x
    oxearth-og.png                                      1280x640 @1x
    oxearth-hook-demo.gif                               800x460, packed with scripts/pack_gif.swift

The SwiftUI captures in `assets/` are read, never written.

Usage:
    .venv/bin/python scripts/render_assets.py
    .venv/bin/python scripts/render_assets.py --only hero-light og
"""

from __future__ import annotations

import argparse
import base64
import shutil
import struct
import subprocess
import sys
from pathlib import Path
from typing import Callable, Optional

from playwright.sync_api import Browser, Page, Playwright, sync_playwright

from oxearth import __version__

REPO_ROOT = Path(__file__).resolve().parent.parent
ASSETS_DIR = REPO_ROOT / "assets"
PACK_GIF_SWIFT = REPO_ROOT / "scripts" / "pack_gif.swift"

TAGLINE = "Talk to your Mac. Keep working."
GIF_MAX_BYTES = 1_500_000


# ---------------------------------------------------------------------------
# Design tokens (shared with oxearth.dev)
# ---------------------------------------------------------------------------

THEMES = {
    "light": {
        "paper": "#F5F2EB",
        "plinth": "#FAF8F4",
        "plinth-deep": "#ECE7DC",
        "ink": "#161B1E",
        "muted": "#4A5258",
        "jade": "#116A5B",
        "jade-soft": "rgba(17, 106, 91, 0.10)",
        "brass": "#A87B28",
        "brass-soft": "rgba(168, 123, 40, 0.28)",
        "rule": "rgba(22, 27, 30, 0.13)",
        "rule-strong": "rgba(22, 27, 30, 0.26)",
        "shadow": "0 1px 0 rgba(255,255,255,0.8) inset, 0 22px 44px -26px rgba(22,27,30,0.30)",
    },
    "dark": {
        "paper": "#121110",
        "plinth": "#1A1816",
        "plinth-deep": "#22201D",
        "ink": "#F2EEE6",
        "muted": "#A8A39A",
        "jade": "#2EC49C",
        "jade-soft": "rgba(46, 196, 156, 0.13)",
        "brass": "#DEB055",
        "brass-soft": "rgba(222, 176, 85, 0.30)",
        "rule": "rgba(242, 238, 230, 0.12)",
        "rule-strong": "rgba(242, 238, 230, 0.26)",
        "shadow": "0 1px 0 rgba(255,255,255,0.04) inset, 0 24px 48px -26px rgba(0,0,0,0.80)",
    },
}

FONT_HREF = (
    "https://fonts.googleapis.com/css2?"
    "family=Fraunces:ital,opsz,SOFT,wght@0,9..144,50,400..600;1,9..144,50,400..500"
    "&family=IBM+Plex+Mono:wght@400;500"
    "&family=Plus+Jakarta+Sans:wght@400;500;600;700&display=swap"
)
FONT_PROBES = [
    '500 48px "Fraunces"',
    'italic 400 48px "Fraunces"',
    '400 16px "Plus Jakarta Sans"',
    '600 16px "Plus Jakarta Sans"',
    '400 12px "IBM Plex Mono"',
    '500 12px "IBM Plex Mono"',
]


def theme_css() -> str:
    out = []
    for name, tokens in THEMES.items():
        selector = ':root,[data-theme="light"]' if name == "light" else '[data-theme="dark"]'
        body = ";".join(f"--{k}:{v}" for k, v in tokens.items())
        out.append(f"{selector}{{{body}}}")
    return "\n".join(out)


BASE_CSS = """
:root {
  --chamber: #1A1816;
  --chamber-ink: #F2EEE6;
  --chamber-muted: #A8A39A;
  --chamber-jade: #2EC49C;
  --chamber-brass: #DEB055;
  --font-serif: "Fraunces", Georgia, "Times New Roman", serif;
  --font-sans: "Plus Jakarta Sans", -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
  --font-mono: "IBM Plex Mono", "SF Mono", ui-monospace, Menlo, monospace;
}
* { box-sizing: border-box; margin: 0; padding: 0; }
html, body { width: 100%; height: 100%; overflow: hidden; }
body {
  font-family: var(--font-sans);
  color: var(--ink);
  -webkit-font-smoothing: antialiased;
  text-rendering: optimizeLegibility;
  position: relative;
}
.serif { font-family: var(--font-serif); font-variation-settings: "opsz" 144, "SOFT" 50; font-weight: 500; }
.mono { font-family: var(--font-mono); }
.inflect { font-family: var(--font-serif); font-style: italic; font-weight: 400; color: var(--jade); }
.abs { position: absolute; }
.grat { position: absolute; inset: 0; pointer-events: none; }
.grat * { stroke: var(--rule); }
.grat .b { stroke: var(--brass-soft); }
.kicker {
  font-family: var(--font-mono);
  font-size: 12px;
  font-weight: 500;
  letter-spacing: 0.16em;
  text-transform: uppercase;
  color: var(--jade);
}
.keycap {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  min-width: 30px;
  height: 28px;
  padding: 0 9px;
  font-family: var(--font-mono);
  font-size: 13px;
  font-weight: 500;
  color: var(--ink);
  background: var(--plinth);
  border: 1px solid var(--rule-strong);
  border-bottom-width: 2px;
  border-radius: 7px;
}
.icon { fill: none; stroke: currentColor; stroke-width: 1.6; stroke-linecap: round; stroke-linejoin: round; }
.icon .acc { stroke: var(--brass); }
"""


def fill(template: str, **values: str) -> str:
    for key, value in values.items():
        template = template.replace(f"%%{key}%%", value)
    return template


def doc(body: str, css: str = "", theme: str = "light", transparent: bool = False, script: str = "") -> str:
    background = "transparent" if transparent else "var(--paper)"
    return (
        '<!doctype html><html lang="en" data-theme="' + theme + '"><head><meta charset="utf-8">'
        "<title>OxEarth — " + TAGLINE + "</title>"
        '<link rel="preconnect" href="https://fonts.googleapis.com">'
        '<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>'
        '<link rel="stylesheet" href="' + FONT_HREF + '">'
        "<style>" + theme_css() + BASE_CSS + "body{background:" + background + "}" + css + "</style>"
        "</head><body>" + body + "<script>" + script + "</script></body></html>"
    )


def data_uri(path: Path) -> str:
    return "data:image/png;base64," + base64.b64encode(path.read_bytes()).decode("ascii")


# ---------------------------------------------------------------------------
# Brand mark: optical-glass jade sphere + spun-brass orbital ring
# ---------------------------------------------------------------------------

def orb_svg(uid: str, size: int, variant: str = "jade", ring: bool = True, halo: bool = False, tilt: float = -24.0) -> str:
    """Return the OxEarth orb. `variant` is "jade" (brand mark) or "obsidian" (large accent)."""
    import math

    if variant == "jade":
        stops = [(0, "#C9F8E8"), (0.20, "#55DEB5"), (0.50, "#1B9C80"), (0.80, "#0B5F4E"), (1, "#06382F")]
        rim, caustic, spec_alpha, halo_color = "#A6F2DA", "#86F2D0", 0.78, "rgba(46,196,156,0.30)"
    else:
        stops = [(0, "#5C554E"), (0.22, "#38332E"), (0.55, "#201D1A"), (0.85, "#100E0D"), (1, "#080706")]
        rim, caustic, spec_alpha, halo_color = "#2EC49C", "#2EC49C", 0.42, "rgba(46,196,156,0.16)"
    grid_alpha = 0.16 if variant == "jade" else 0.07

    sphere_stops = "".join(f'<stop offset="{o}" stop-color="{c}"/>' for o, c in stops)
    theta = 0.16 * math.pi
    bead_x = 80 + 70 * math.cos(theta)
    bead_y = 80 + 21 * math.sin(theta)

    halo_markup = f'<circle cx="80" cy="80" r="76" fill="url(#{uid}-halo)"/>' if halo else ""
    back_ring = front_ring = ""
    if ring:
        back_ring = (
            f'<g transform="rotate({tilt} 80 80)">'
            f'<path d="M 10 80 A 70 21 0 0 1 150 80" stroke="url(#{uid}-brass)" stroke-width="2.2" stroke-linecap="round" opacity="0.5"/></g>'
        )
        front_ring = (
            f'<g transform="rotate({tilt} 80 80)">'
            f'<path d="M 150 80 A 70 21 0 0 1 10 80" stroke="url(#{uid}-brass)" stroke-width="3.2" stroke-linecap="round"/>'
            f'<circle cx="{bead_x:.2f}" cy="{bead_y:.2f}" r="4.6" fill="#F7E6B4" stroke="#A87B28" stroke-width="1.6"/></g>'
        )

    return f"""
<svg width="{size}" height="{size}" viewBox="0 0 160 160" fill="none" xmlns="http://www.w3.org/2000/svg" style="overflow:visible">
  <defs>
    <radialGradient id="{uid}-halo" cx="50%" cy="50%" r="50%">
      <stop offset="0" stop-color="{halo_color}"/><stop offset="1" stop-color="{halo_color}" stop-opacity="0"/>
    </radialGradient>
    <radialGradient id="{uid}-sphere" cx="36%" cy="30%" r="78%">{sphere_stops}</radialGradient>
    <radialGradient id="{uid}-fresnel" cx="50%" cy="50%" r="50%">
      <stop offset="0" stop-color="{rim}" stop-opacity="0"/>
      <stop offset="0.74" stop-color="{rim}" stop-opacity="0"/>
      <stop offset="0.92" stop-color="{rim}" stop-opacity="0.26"/>
      <stop offset="1" stop-color="{rim}" stop-opacity="0.85"/>
    </radialGradient>
    <linearGradient id="{uid}-brass" x1="10" y1="80" x2="150" y2="80" gradientUnits="userSpaceOnUse">
      <stop offset="0" stop-color="#E9C979"/><stop offset="0.42" stop-color="#A87B28"/>
      <stop offset="0.74" stop-color="#DEB055"/><stop offset="1" stop-color="#8E6420"/>
    </linearGradient>
    <filter id="{uid}-soft" x="-60%" y="-60%" width="220%" height="220%"><feGaussianBlur stdDeviation="2.4"/></filter>
    <filter id="{uid}-caustic" x="-60%" y="-60%" width="220%" height="220%"><feGaussianBlur stdDeviation="4.2"/></filter>
    <filter id="{uid}-fine" x="-60%" y="-60%" width="220%" height="220%"><feGaussianBlur stdDeviation="0.55"/></filter>
    <clipPath id="{uid}-clip"><circle cx="80" cy="80" r="44"/></clipPath>
  </defs>
  {halo_markup}
  {back_ring}
  <circle cx="80" cy="80" r="44" fill="url(#{uid}-sphere)"/>
  <g clip-path="url(#{uid}-clip)">
    <g opacity="{grid_alpha}" stroke="#FFFFFF" stroke-width="0.9">
      <ellipse cx="80" cy="80" rx="18" ry="44"/><ellipse cx="80" cy="80" rx="32" ry="44"/>
      <path d="M 36 66 Q 80 76 124 66"/><path d="M 36 94 Q 80 104 124 94"/>
    </g>
    <ellipse cx="100" cy="106" rx="26" ry="11" transform="rotate(-38 100 106)" fill="{caustic}" opacity="0.5" filter="url(#{uid}-caustic)"/>
    <circle cx="80" cy="80" r="44" fill="url(#{uid}-fresnel)"/>
    <ellipse cx="63" cy="58" rx="17" ry="9" transform="rotate(-34 63 58)" fill="#FFFFFF" opacity="{spec_alpha}" filter="url(#{uid}-soft)"/>
    <circle cx="55" cy="51" r="2.8" fill="#FFFFFF" opacity="0.92" filter="url(#{uid}-fine)"/>
  </g>
  <circle cx="80" cy="80" r="43.5" stroke="#FFFFFF" stroke-opacity="0.30" stroke-width="1"/>
  {front_ring}
</svg>"""


def graticule(
    w: int,
    h: int,
    cx: float,
    cy: float,
    radii: tuple[int, ...] = (130, 230, 340, 470, 620),
    tilt: float = -24.0,
    fade: Optional[tuple[int, int]] = None,
    axes: bool = True,
) -> str:
    """Hairline instrument-atlas ornament. `fade=(solid_y, clear_y)` keeps body copy free of lines."""
    mask = ""
    if fade:
        gradient = f"linear-gradient(to bottom,#000 {fade[0]}px,transparent {fade[1]}px)"
        mask = f' style="-webkit-mask-image:{gradient};mask-image:{gradient}"'
    reach = radii[3]
    parts = [f'<svg class="grat" width="{w}" height="{h}" viewBox="0 0 {w} {h}" fill="none"{mask}>']
    for i, r in enumerate(radii):
        dash = ' stroke-dasharray="3 7"' if i % 2 else ""
        parts.append(f'<circle cx="{cx}" cy="{cy}" r="{r}" stroke-width="1"{dash}/>')
    parts.append(f'<ellipse class="b" cx="{cx}" cy="{cy}" rx="{radii[2] * 1.5}" ry="{radii[2] * 0.42}" transform="rotate({tilt} {cx} {cy})" stroke-width="1"/>')
    parts.append(f'<ellipse cx="{cx}" cy="{cy}" rx="{radii[3] * 1.45}" ry="{radii[3] * 0.40}" transform="rotate({tilt} {cx} {cy})" stroke-width="1" stroke-dasharray="2 8"/>')
    if axes:
        parts.append(f'<line x1="{cx - reach}" y1="{cy}" x2="{cx + reach}" y2="{cy}" stroke-width="1"/><line x1="{cx}" y1="{cy - reach}" x2="{cx}" y2="{cy + reach}" stroke-width="1"/>')
    parts.append("</svg>")
    parts.append(f'<svg class="grat" width="{w}" height="{h}" viewBox="0 0 {w} {h}" fill="none">')
    for x in range(0, w + 1, 32):
        tall = 9 if (x // 32) % 4 == 0 else 4
        parts.append(f'<line x1="{x}" y1="{h}" x2="{x}" y2="{h - tall}" stroke-width="1"/>')
    parts.append("</svg>")
    return "".join(parts)


OPTION_KEY = (
    '<svg width="12" height="12" viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.7" '
    'stroke-linecap="round" stroke-linejoin="round" aria-label="Option"><path d="M1 3h3l4 6h3M8 3h3"/></svg>'
)


ICONS = {
    "eye": '<path d="M3 20 Q20 5 37 20 Q20 35 3 20Z"/><circle cx="20" cy="20" r="5.2" class="acc"/><circle cx="20" cy="20" r="1.5" fill="currentColor" stroke="none"/>',
    "steps": '<circle cx="9" cy="10" r="3"/><path d="M15 10h21"/><circle cx="14" cy="20" r="3"/><path d="M20 20h16"/><circle cx="19" cy="30" r="3" class="acc"/><path d="M25 30h11" class="acc"/>',
    "settle": '<path d="M3 20 C5 6 9 6 11 20 S16 34 18 20 S22 12 24 20 S27 25 29 20 S31 19 32 20"/><path d="M32 20h6" class="acc"/>',
    "pause": '<circle cx="20" cy="20" r="15.5"/><path d="M16 14v12M24 14v12" stroke-width="2.4" class="acc"/>',
    "parallel": '<path d="M5 10h24m-5-4 5 4-5 4M5 20h30m-5-4 5 4-5 4" /><path d="M5 30h20m-5-4 5 4-5 4" class="acc"/>',
    "watch": '<circle cx="20" cy="20" r="15.5"/><path d="M20 10v10l7 4" class="acc"/><circle cx="20" cy="20" r="1.5" fill="currentColor" stroke="none"/>',
    "shield": '<path d="M20 4 L33 9 V19 C33 27 27 33 20 36 C13 33 7 27 7 19 V9Z"/><path d="M14 20l4.5 4.5L27 15" class="acc"/>',
    "lock": '<rect x="8" y="18" width="24" height="17" rx="3.5"/><path d="M13 18v-5a7 7 0 0 1 14 0v5"/><circle cx="20" cy="26.5" r="2.2" class="acc"/>',
    "mic": '<rect x="15" y="5" width="10" height="19" rx="5"/><path d="M9.5 19a10.5 10.5 0 0 0 21 0" class="acc"/><path d="M20 30v6M14 36h12"/>',
}


def icon(name: str, size: int = 40) -> str:
    return f'<svg class="icon" width="{size}" height="{size}" viewBox="0 0 40 40" aria-hidden="true">{ICONS[name]}</svg>'


# ---------------------------------------------------------------------------
# 1. Logos
# ---------------------------------------------------------------------------

LOGO_CSS = """
.lock { width: 960px; height: 240px; display: flex; align-items: center; justify-content: center; gap: 20px; }
.lock svg { display: block; }
.word { font-size: 120px; line-height: 1; letter-spacing: -0.02em; color: var(--ink); }
.tag { margin: 12px 0 0 4px; font-size: 29px; font-weight: 500; letter-spacing: 0.004em; color: var(--muted); }
"""


def html_logo(dark: bool) -> str:
    body = fill(
        '<div class="lock">%%ORB%%<div><div class="word serif">OxEarth</div>'
        '<div class="tag">' + TAGLINE + "</div></div></div>",
        ORB=orb_svg("logo", 204, halo=False),
    )
    return doc(body, LOGO_CSS, theme="dark" if dark else "light", transparent=True)


# ---------------------------------------------------------------------------
# 2. Hero
# ---------------------------------------------------------------------------

HERO_CSS = """
.stage { position: relative; width: 1280px; height: 680px; overflow: hidden; }
.brand { position: absolute; left: 64px; top: 50px; display: flex; align-items: center; gap: 10px; }
.brand .name { font-size: 24px; letter-spacing: -0.01em; }
.copy { position: absolute; left: 64px; top: 132px; width: 700px; }
.copy h1 { margin-top: 20px; font-size: 80px; line-height: 1.02; letter-spacing: -0.025em; }
.copy h1 .inflect { display: block; }
.copy p { margin-top: 26px; width: 480px; font-size: 18.5px; line-height: 1.6; color: var(--muted); }
.prompt {
  position: absolute; left: 64px; top: 478px; width: 540px; height: 64px;
  display: flex; align-items: center; gap: 14px; padding: 0 14px 0 12px;
  background: var(--plinth); border: 1px solid var(--rule-strong); border-radius: 18px; box-shadow: var(--shadow);
}
.prompt .mic { width: 38px; height: 38px; border-radius: 50%; background: var(--jade-soft); color: var(--jade); display: grid; place-items: center; }
.prompt .mic .icon { width: 20px; height: 20px; }
.prompt .text { flex: 1; font-size: 16.5px; font-weight: 500; }
.prompt .keys { display: flex; gap: 6px; }
.note { position: absolute; left: 64px; top: 560px; font-family: var(--font-mono); font-size: 11.5px; letter-spacing: 0.04em; color: var(--muted); }
.orbacc { position: absolute; left: 600px; top: 160px; }
.menubar {
  position: absolute; left: 0; top: 0; right: 0; height: 28px;
  background: var(--plinth); border-bottom: 1px solid var(--rule); display: flex; align-items: center; gap: 14px; padding: 0 22px 0 24px;
}
.menubar i { display: block; width: 36px; height: 7px; border-radius: 3px; background: var(--rule); }
.menubar i.sq { width: 10px; height: 10px; border-radius: 50%; background: var(--rule-strong); }
.menubar i.r { width: 14px; height: 8px; background: var(--rule-strong); }
.menubar .gap { flex: 1; }
.menubar .slot { position: absolute; left: 1021px; top: 3px; width: 34px; height: 22px; border-radius: 6px; background: var(--jade-soft); display: grid; place-items: center; }
.shot { position: absolute; left: 860px; top: 40px; width: 356px; }
.shot img { display: block; max-width: 100%; max-height: 586px; margin-inline: auto;
  filter: drop-shadow(0 26px 30px rgba(18,17,16,0.30)) drop-shadow(0 4px 8px rgba(18,17,16,0.18)); }
.caption {
  position: absolute; left: 860px; top: 642px; width: 356px; text-align: center;
  font-family: var(--font-mono); font-size: 11.5px; letter-spacing: 0.1em; text-transform: uppercase; color: var(--muted);
}
.foot { position: absolute; left: 64px; width: 700px; top: 640px; height: 1px; background: var(--rule); }
.footl { position: absolute; left: 64px; top: 648px; font-family: var(--font-mono); font-size: 11.5px; letter-spacing: 0.1em; color: var(--muted); }
"""


def html_hero(dark: bool) -> str:
    shot = data_uri(ASSETS_DIR / ("oxearth-popover-dark.png" if dark else "oxearth-popover-light.png"))
    body = fill(
        """
<div class="stage">
  %%GRAT%%
  <div class="brand">%%MARK%%<span class="name serif">OxEarth</span></div>
  <div class="copy">
    <div class="kicker">macOS &middot; v%%VERSION%%</div>
    <h1 class="serif">Talk to your Mac.<span class="inflect">Keep working.</span></h1>
    <p>Run a browser task or control a Mac app without moving the pointer. OxEarth asks before high-risk actions.</p>
  </div>
  <div class="prompt">
    <div class="mic">%%MIC%%</div>
    <div class="text">Check the weather in my Work profile</div>
    <div class="keys"><span class="keycap">%%OPTION%%</span><span class="keycap">Space</span></div>
  </div>
  <div class="note">Press ⌥Space to open the prompt. Backup: ⌘⇧O.</div>
  <div class="orbacc">%%ACCENT%%</div>
  <div class="menubar"><i class="sq"></i><i></i><i></i><i></i><div class="gap"></div><i class="r"></i><i class="sq"></i><i class="r"></i><div class="slot">%%TINY%%</div></div>
  <div class="shot"><img src="%%SHOT%%" alt="Sample macOS menu-bar preview"></div>
  <div class="caption">Sample macOS menu-bar preview</div>
  <div class="foot"></div>
  <div class="footl">OXEARTH.DEV</div>
</div>""",
        GRAT=graticule(1280, 680, 800, 380),
        MARK=orb_svg("hero-mark", 44, ring=True),
        OPTION=OPTION_KEY,
        VERSION=__version__,
        MIC=icon("mic", 20),
        ACCENT=orb_svg("hero-accent", 440, variant="obsidian", halo=True),
        TINY=orb_svg("hero-tiny", 24),
        SHOT=shot,
    )
    return doc(body, HERO_CSS, theme="dark" if dark else "light")


# ---------------------------------------------------------------------------
# 3. How it works
# ---------------------------------------------------------------------------

HOW_CSS = """
.stage { position: relative; width: 1280px; height: 680px; overflow: hidden; }
.head { position: absolute; left: 64px; top: 46px; }
.head h2 { margin-top: 14px; font-size: 52px; line-height: 1.05; letter-spacing: -0.02em; }
.route { position: absolute; left: 64px; right: 64px; top: 176px; height: 1px; background: var(--rule-strong); }
.cols { position: absolute; left: 64px; top: 170px; width: 1152px; display: flex; }
.col { width: 288px; padding: 0 28px 0 0; position: relative; }
.col + .col { padding-left: 28px; border-left: 1px solid var(--rule); }
.node { width: 13px; height: 13px; border-radius: 50%; background: var(--jade); box-shadow: 0 0 0 5px var(--paper); position: relative; margin-left: -6px; }
.col + .col .node { margin-left: -35px; }
.node.brass { background: var(--paper); border: 2px solid var(--brass); }
.col .glyph { margin-top: 26px; color: var(--jade); }
.col h3 { margin-top: 18px; min-height: 68px; font-size: 25px; line-height: 1.2; font-weight: 500; letter-spacing: -0.01em; }
.col h3 .idx { font-family: var(--font-mono); font-size: 14px; font-weight: 500; color: var(--jade); letter-spacing: 0.04em; margin-right: 4px; vertical-align: 3px; }
.col p { margin-top: 10px; font-size: 15px; line-height: 1.6; color: var(--muted); min-height: 96px; }
.plate {
  margin-top: 8px; height: 122px; width: 252px; background: var(--plinth); border: 1px solid var(--rule); border-radius: 12px;
  padding: 14px; box-shadow: var(--shadow); overflow: hidden; position: relative;
}
.plate .row { display: flex; align-items: center; gap: 8px; font-size: 13px; font-weight: 500; margin-bottom: 9px; }
.plate .row .dot { width: 14px; height: 14px; border-radius: 50%; background: var(--jade); display: grid; place-items: center; flex: none; }
.plate .row .dot.hollow { background: transparent; border: 1.5px dashed var(--rule-strong); }
.plate .row .dot svg { width: 8px; height: 8px; stroke: var(--plinth); fill: none; stroke-width: 2.4; stroke-linecap: round; stroke-linejoin: round; }
.plate .mini { display: flex; align-items: center; gap: 8px; height: 40px; padding: 0 8px; border: 1px solid var(--rule-strong); border-radius: 12px; font-size: 12.5px; font-weight: 500; }
.plate .mini .mic { width: 22px; height: 22px; border-radius: 50%; background: var(--jade-soft); color: var(--jade); display: grid; place-items: center; flex: none; }
.plate .mini .keycap { height: 22px; min-width: 22px; font-size: 11px; padding: 0 6px; border-radius: 5px; }
.plate .mini .t { flex: 1; white-space: nowrap; overflow: hidden; }
.plate .label { font-family: var(--font-mono); font-size: 10.5px; letter-spacing: 0.1em; text-transform: uppercase; color: var(--muted); }
.plate.shot { padding: 0; background: #1A1816; border-color: var(--rule-strong); }
.plate.shot img { display: block; width: 100%; height: 100%; object-fit: cover; }
.fine { position: absolute; left: 64px; right: 64px; top: 626px; height: 1px; background: var(--rule); }
.finel { position: absolute; left: 64px; top: 638px; font-family: var(--font-mono); font-size: 11.5px; letter-spacing: 0.1em; color: var(--muted); }
.finer { position: absolute; right: 64px; top: 638px; font-family: var(--font-mono); font-size: 11.5px; letter-spacing: 0.1em; color: var(--muted); }
"""

CHECK = '<svg viewBox="0 0 10 10"><path d="M2 5.2l2 2 4-4.4"/></svg>'


def html_how_it_works() -> str:
    confirm = data_uri(ASSETS_DIR / "oxearth-confirm-dark.png")
    steps = [
        ("01", "Listen &amp; See", "eye",
         "Speak or type a request. OxEarth looks at what is on your screen to understand where you are.",
         '<div class="plate"><div class="label">Prompt</div><div class="mini" style="margin-top:10px">'
         '<span class="mic">' + icon("mic", 12) + '</span><span class="t">Weather in my Work profile</span></div>'
         '<div style="display:flex;gap:6px;margin-top:10px;justify-content:flex-end"><span class="keycap">' + OPTION_KEY + '</span><span class="keycap">Space</span></div></div>'),
        ("02", "Plan Step by Step", "steps",
         "Your request becomes a short list of small steps, done one at a time and checked as it goes.",
         '<div class="plate"><div class="label" style="margin-bottom:10px">Plan</div>'
         '<div class="row"><span class="dot">' + CHECK + '</span>Open Chrome (Work profile)</div>'
         '<div class="row"><span class="dot">' + CHECK + '</span>Search today&rsquo;s weather</div>'
         '<div class="row"><span class="dot hollow"></span>Read the forecast</div></div>'),
        ("03", "Wait for Screen to Settle", "settle",
         "After each action it waits for the screen to stop changing, not for a fixed amount of time.",
         '<div class="plate"><div class="label">Screen</div>'
         '<svg width="224" height="62" viewBox="0 0 224 62" fill="none" style="margin-top:8px">'
         '<path d="M2 31 C14 -2 26 -2 36 31 S58 64 68 31 S84 8 94 31 S108 44 116 31 S126 24 134 31 S142 34 150 31 L222 31" stroke="var(--jade)" stroke-width="1.8" stroke-linecap="round"/>'
         '<circle cx="150" cy="31" r="4.5" fill="var(--brass)"/></svg>'
         '<div class="label" style="margin-top:2px;color:var(--brass)">Settled &middot; ready</div></div>'),
        ("04", "Pause Before Irreversible Actions", "pause",
         "Before anything that can&rsquo;t be undone, like sending a message, it stops and asks for your okay.",
         '<div class="plate shot"><img src="' + confirm + '" alt="Approval Pause sample"></div>'),
    ]
    cols = ""
    for i, (idx, title, glyph, text, plate) in enumerate(steps):
        node = '<div class="node brass"></div>' if i == 3 else '<div class="node"></div>'
        cols += (
            f'<div class="col">{node}<div class="glyph">{icon(glyph, 40)}</div>'
            f'<h3 class="serif"><span class="idx">{idx}</span>&middot; {title}</h3><p>{text}</p>{plate}</div>'
        )
    body = fill(
        """
<div class="stage">
  %%GRAT%%
  <div class="head"><div class="kicker">How it works</div>
    <h2 class="serif">Four calm steps, <span class="inflect">every time.</span></h2></div>
  <div class="route"></div>
  <div class="cols">%%COLS%%</div>
  <div class="fine"></div>
  <div class="finel">OXEARTH.DEV</div>
  <div class="finer">ILLUSTRATED OVERVIEW &middot; SAMPLE APPROVAL PAUSE FROM THE APP</div>
</div>""",
        GRAT=graticule(1280, 680, 1010, 120, radii=(150, 260, 380, 520, 680), fade=(110, 300), axes=False),
        COLS=cols,
    )
    return doc(body, HOW_CSS, theme="light")


# ---------------------------------------------------------------------------
# 4. Capabilities
# ---------------------------------------------------------------------------

CAP_CSS = """
.stage { position: relative; width: 1280px; height: 680px; overflow: hidden; }
.head { position: absolute; left: 64px; top: 46px; }
.head h2 { margin-top: 14px; font-size: 52px; line-height: 1.05; letter-spacing: -0.02em; }
.headr { position: absolute; right: 64px; top: 76px; width: 330px; font-size: 15px; line-height: 1.6; color: var(--muted); }
.grid {
  position: absolute; left: 64px; top: 176px; width: 1152px; height: 444px;
  display: grid; grid-template-columns: repeat(3, 1fr); grid-template-rows: repeat(2, 1fr);
  border-top: 1px solid var(--rule-strong); border-bottom: 1px solid var(--rule-strong);
}
.tile { position: relative; padding: 30px 30px 0 0; }
.tile:nth-child(3n+2), .tile:nth-child(3n) { padding-left: 30px; border-left: 1px solid var(--rule); }
.tile:nth-child(-n+3) { border-bottom: 1px solid var(--rule); }
.tile .top { display: flex; justify-content: space-between; align-items: flex-start; }
.tile .icon { color: var(--jade); }
.tile .num { font-family: var(--font-mono); font-size: 12px; letter-spacing: 0.1em; color: var(--brass); margin-top: 2px; }
.tile h3 { margin-top: 18px; font-size: 27px; line-height: 1.15; font-weight: 500; letter-spacing: -0.012em; }
.tile p { margin-top: 10px; font-size: 15px; line-height: 1.6; color: var(--muted); max-width: 310px; }
.reg { position: absolute; width: 11px; height: 11px; }
.reg::before, .reg::after { content: ""; position: absolute; background: var(--brass); }
.reg::before { left: 5px; top: 0; width: 1px; height: 11px; }
.reg::after { top: 5px; left: 0; height: 1px; width: 11px; }
.fine { position: absolute; left: 64px; right: 64px; top: 640px; height: 1px; background: var(--rule); }
.finel { position: absolute; left: 64px; top: 650px; font-family: var(--font-mono); font-size: 11.5px; letter-spacing: 0.1em; color: var(--muted); }
"""


def html_capabilities() -> str:
    tiles = [
        ("parallel", "Parallel Tasks", "Start a second job while the first is still running. Each one reports back on its own."),
        ("watch", "Quiet Local Watches", "Ask it to keep an eye on something, like a long export, and tell you when it is done."),
        ("shield", "Approval Pauses", "Before anything that can&rsquo;t be undone, OxEarth stops and asks. Esc means no."),
        ("settle", "Reactive Screen Settle", "It waits for the screen to finish changing, instead of guessing with a fixed delay."),
        ("lock", "Private Habit Memory", "Your routines are remembered in a private file that stays on your Mac."),
        ("mic", "On-Device Voice", "Your speech turns into text on your Mac by default."),
    ]
    cells = "".join(
        f'<div class="tile"><div class="top">{icon(name, 38)}<span class="num">0{i + 1}</span></div>'
        f'<h3 class="serif">{title}</h3><p>{text}</p></div>'
        for i, (name, title, text) in enumerate(tiles)
    )
    regs = "".join(
        f'<div class="reg" style="left:{x}px;top:{y}px"></div>'
        for x, y in ((58, 170), (1210, 170), (58, 614), (1210, 614))
    )
    body = fill(
        """
<div class="stage">
  %%GRAT%%
  <div class="head"><div class="kicker">Capabilities</div>
    <h2 class="serif">Made for the <span class="inflect">whole workday.</span></h2></div>
  <div class="headr">Six small things that keep your hands on your own work while OxEarth handles the rest.</div>
  <div class="grid">%%CELLS%%</div>
  %%REGS%%
  <div class="fine"></div>
  <div class="finel">OXEARTH.DEV</div>
</div>""",
        GRAT=graticule(1280, 680, 1100, 90, radii=(150, 260, 380, 520, 680), fade=(110, 300), axes=False),
        CELLS=cells,
        REGS=regs,
    )
    return doc(body, CAP_CSS, theme="light")


# ---------------------------------------------------------------------------
# 5. Privacy flow
# ---------------------------------------------------------------------------

PRIV_CSS = """
.stage { position: relative; width: 1280px; height: 640px; overflow: hidden; }
.head { position: absolute; left: 64px; top: 42px; }
.head h2 { margin-top: 14px; font-size: 50px; line-height: 1.05; letter-spacing: -0.02em; }
.headr { position: absolute; right: 64px; top: 70px; width: 330px; font-size: 15px; line-height: 1.6; color: var(--muted); }
.panel { position: absolute; top: 160px; width: 560px; height: 420px; border-radius: 6px; padding: 30px 34px; overflow: hidden; }
.panel.local { left: 64px; background: var(--chamber); border: 1px solid #2B2824; color: var(--chamber-ink); box-shadow: 0 30px 50px -30px rgba(18,17,16,0.55); }
.panel.sent { right: 64px; background: var(--plinth); border: 1px solid var(--rule-strong); box-shadow: var(--shadow); }
.panel .deco { position: absolute; right: -90px; bottom: -110px; opacity: 1; }
.panel .deco * { stroke: rgba(242,238,230,0.08); }
.panel .tag { font-family: var(--font-mono); font-size: 11.5px; font-weight: 500; letter-spacing: 0.16em; text-transform: uppercase; }
.local .tag { color: var(--chamber-jade); }
.sent .tag { color: var(--brass); }
.panel h3 { margin-top: 10px; font-size: 32px; line-height: 1.12; letter-spacing: -0.015em; font-weight: 500; }
.panel ul { list-style: none; margin-top: 24px; position: relative; }
.panel li { display: flex; gap: 14px; align-items: flex-start; padding: 11px 0; border-top: 1px solid var(--rule); }
.local li { border-top-color: rgba(242,238,230,0.10); }
.panel li .tick { flex: none; width: 22px; height: 22px; margin-top: 2px; border-radius: 50%; display: grid; place-items: center; }
.local li .tick { background: rgba(46,196,156,0.16); color: var(--chamber-jade); }
.sent li .tick { background: rgba(168,123,40,0.14); color: var(--brass); }
.tick svg { width: 11px; height: 11px; fill: none; stroke: currentColor; stroke-width: 2.2; stroke-linecap: round; stroke-linejoin: round; }
.panel li b { display: block; font-size: 17px; font-weight: 600; line-height: 1.3; }
.panel li span { display: block; margin-top: 2px; font-size: 14px; line-height: 1.45; }
.local li span { color: var(--chamber-muted); }
.sent li span { color: var(--muted); }
.choice { position: absolute; left: 34px; right: 34px; bottom: 28px; padding: 14px 16px; border: 1px dashed var(--brass-soft); border-radius: 8px; background: rgba(168,123,40,0.06); }
.choice .tag { display: block; color: var(--brass); }
.choice p { margin-top: 6px; font-size: 14.5px; line-height: 1.5; color: var(--muted); }
.bridge { position: absolute; left: 640px; top: 160px; height: 420px; width: 1px; border-left: 1px dashed var(--rule-strong); }
.badge {
  position: absolute; left: 618px; top: 348px; width: 44px; height: 44px; border-radius: 50%;
  background: var(--paper); border: 1.5px solid var(--brass); color: var(--brass); display: grid; place-items: center;
}
.badge svg { width: 20px; height: 20px; fill: none; stroke: currentColor; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; }
.fine { position: absolute; left: 64px; right: 64px; top: 604px; height: 1px; background: var(--rule); }
.finel { position: absolute; left: 64px; top: 614px; font-family: var(--font-mono); font-size: 11.5px; letter-spacing: 0.1em; color: var(--muted); }
.finer { position: absolute; right: 64px; top: 614px; font-family: var(--font-mono); font-size: 11.5px; letter-spacing: 0.1em; color: var(--muted); }
"""


def html_privacy() -> str:
    def items(rows: list[tuple[str, str]]) -> str:
        return "".join(f'<li><div class="tick">{CHECK}</div><div><b>{t}</b><span>{s}</span></div></li>' for t, s in rows)

    local = items([
        ("Passwords and secure fields", "Kept out of every request."),
        ("Your private habit file", "Learned routines live in a local file."),
        ("On-device speech by default", "Your voice is turned into text on your Mac."),
        ("Local watch checks", "Screen watches run on your Mac."),
    ])
    sent = items([
        ("Your request", "What you typed or said, as text."),
        ("Visible screen context, when needed", "Only what the task needs to see."),
        ("Minimal, relevant hints", "Short notes that help it do the job."),
    ])
    body = fill(
        """
<div class="stage">
  %%GRAT%%
  <div class="head"><div class="kicker">Privacy</div><h2 class="serif">What <span class="inflect">leaves</span> your Mac</h2></div>
  <div class="headr">You choose the model. Here is what stays put, and what goes to it.</div>
  <div class="panel local">
    <svg class="deco" width="420" height="420" viewBox="0 0 420 420" fill="none"><circle cx="210" cy="210" r="90"/><circle cx="210" cy="210" r="150" stroke-dasharray="3 7"/><circle cx="210" cy="210" r="205"/><ellipse cx="210" cy="210" rx="205" ry="70" transform="rotate(-24 210 210)"/></svg>
    <div class="tag">01 &middot; Local</div>
    <h3 class="serif">Stays on your Mac</h3>
    <ul>%%LOCAL%%</ul>
  </div>
  <div class="bridge"></div>
  <div class="panel sent">
    <div class="tag">02 &middot; Sent</div>
    <h3 class="serif">Sent only to your chosen model</h3>
    <ul>%%SENT%%</ul>
    <div class="choice"><span class="tag">Your choice</span><p>You pick which model receives these.</p></div>
  </div>
  <div class="badge"><svg viewBox="0 0 20 20"><path d="M4 10h11M11 5.5 15.5 10 11 14.5"/></svg></div>
  <div class="fine"></div>
  <div class="finel">OXEARTH.DEV</div>
  <div class="finer">ILLUSTRATION OF DATA FLOW</div>
</div>""",
        GRAT=graticule(1280, 640, 640, 100, radii=(160, 270, 400, 540, 700), fade=(110, 300), axes=False),
        LOCAL=local,
        SENT=sent,
    )
    return doc(body, PRIV_CSS, theme="light")


# ---------------------------------------------------------------------------
# 6. Open Graph / GitHub social card (1280x640 @1x)
# ---------------------------------------------------------------------------

OG_CSS = """
.stage { position: relative; width: 1280px; height: 640px; overflow: hidden; }
.brand { position: absolute; left: 80px; top: 70px; display: flex; align-items: center; gap: 12px; }
.brand .name { font-size: 34px; letter-spacing: -0.012em; }
.copy { position: absolute; left: 80px; top: 196px; }
.copy h1 { font-size: 100px; line-height: 1.0; letter-spacing: -0.03em; }
.copy h1 .inflect { display: block; }
.copy p { margin-top: 30px; width: 590px; font-size: 21px; line-height: 1.55; color: var(--muted); }
.orbacc { position: absolute; left: 720px; top: 110px; }
.foot { position: absolute; left: 80px; right: 80px; top: 580px; height: 1px; background: var(--rule); }
.footl { position: absolute; left: 80px; top: 592px; font-family: var(--font-mono); font-size: 13px; letter-spacing: 0.12em; color: var(--muted); }
.footr { position: absolute; right: 80px; top: 592px; font-family: var(--font-mono); font-size: 13px; letter-spacing: 0.12em; color: var(--muted); }
"""


def html_og() -> str:
    body = fill(
        """
<div class="stage">
  %%GRAT%%
  <div class="brand">%%MARK%%<span class="name serif">OxEarth</span></div>
  <div class="copy">
    <h1 class="serif">Talk to your Mac.<span class="inflect">Keep working.</span></h1>
    <p>A Mac menu-bar app for desktop actions, browser tasks, and local screen watches.</p>
  </div>
  <div class="orbacc">%%ACCENT%%</div>
  <div class="foot"></div>
  <div class="footl">OXEARTH.DEV</div>
  <div class="footr">MACOS &middot; v%%VERSION%%</div>
</div>""",
        GRAT=graticule(1280, 640, 960, 330, radii=(150, 260, 380, 520, 680)),
        MARK=orb_svg("og-mark", 64, ring=True),
        ACCENT=orb_svg("og-accent", 520, variant="obsidian", halo=True),
        VERSION=__version__,
    )
    return doc(body, OG_CSS, theme="light")


# ---------------------------------------------------------------------------
# 7. Comparison
# ---------------------------------------------------------------------------

COMPARE_CSS = """
.stage { position: relative; width: 1280px; height: 460px; overflow: hidden; padding: 48px 64px; }
.head { position: relative; }
.head h2 { margin-top: 10px; font-size: 46px; font-weight: 500; letter-spacing: -0.035em; }
.cards { display: grid; grid-template-columns: repeat(3, 1fr); gap: 20px; margin-top: 24px; position: relative; }
.project { padding: 24px; min-height: 238px; border: 1px solid var(--rule-strong);
  border-radius: 14px; background: var(--plinth); }
.project:first-child { border-color: var(--jade); }
.mark { width: 72px; height: 72px; display: grid; place-items: center; }
.project h3 { margin-top: 10px; font-size: 31px; font-weight: 500; letter-spacing: -0.02em; }
.project p { margin-top: 6px; font-size: 16px; line-height: 1.45; color: var(--muted); max-width: 290px; }
"""

FREEFALL_MARK = """
<svg width="68" height="68" viewBox="0 0 68 68" fill="none" aria-hidden="true">
  <path d="M5 31a29 25 0 0 1 58 0c-6-4-12-4-19 0-7-4-13-4-20 0-7-4-13-4-19 0Z" fill="#D75D26"/>
  <path d="M24 31c0-11 5-23 10-25 5 2 10 14 10 25-7-4-13-4-20 0Z" fill="#F4A363"/>
  <path d="m8 34 23 22m-8-22 11 22m11-22L34 56m26-22L37 56"
        stroke="#A84320" stroke-width="2.1" stroke-linecap="round"/>
  <path d="M29 56h10l-2 7h-6Z" fill="#D75D26"/>
</svg>
"""


def blossom_mark() -> str:
    petal = '<path d="M34 22v-8a11 11 0 0 1 22 0c0 4-2 7-5 9l-13 8"/>'
    petals = "".join(f'<g transform="rotate({angle} 34 34)">{petal}</g>' for angle in range(0, 360, 60))
    return (
        '<svg width="68" height="68" viewBox="-4 -4 76 76" fill="none" stroke="var(--ink)" stroke-width="3.1" '
        f'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{petals}</svg>'
    )


def html_compare() -> str:
    projects = (
        ("OxEarth", orb_svg("compare-orb", 72), "Parallel desktop and browser tasks with local watches."),
        ("Freefall", FREEFALL_MARK, "An open-source Mac companion built around voice control."),
        ("OpenAI Skydive", blossom_mark(), "Computer use inside the ChatGPT Mac app."),
    )
    cards = "".join(
        f'<article class="project"><div class="mark">{mark}</div>'
        f'<h3 class="serif">{name}</h3><p>{description}</p></article>'
        for name, mark, description in projects
    )
    body = fill(
        """
<div class="stage">
  %%GRAT%%
  <header class="head"><div class="kicker">MAC AUTOMATION</div>
    <h2 class="serif">Three ways to control a Mac</h2></header>
  <div class="cards">%%CARDS%%</div>
</div>""",
        GRAT=graticule(1280, 460, 1030, 295, radii=(100, 160, 230, 320, 420), axes=False),
        CARDS=cards,
    )
    return doc(body, COMPARE_CSS)


# ---------------------------------------------------------------------------
# 8. Hook demo GIF (800x460) — one page, driven frame by frame
# ---------------------------------------------------------------------------

GIF_FRAMES = 34
GIF_HOLD = 6
GIF_FADE = 3
GIF_DELAY = 0.11

GIF_CSS = """
.stage { position: relative; width: 800px; height: 460px; overflow: hidden; }
#strip {
  position: absolute; left: 70px; top: 198px; width: 660px; height: 68px;
  display: flex; align-items: center; padding: 0 16px 0 96px; gap: 14px;
  background: var(--plinth); border: 1px solid var(--rule-strong); border-radius: 20px; box-shadow: var(--shadow);
}
#strip.sent { border-color: var(--jade); }
#typed { flex: 1; font-size: 16px; font-weight: 500; white-space: nowrap; }
#caret { display: inline-block; width: 2px; height: 20px; margin-left: 2px; background: var(--jade); vertical-align: -4px; }
.keys { display: flex; gap: 6px; }
.keycap.down { background: var(--brass-soft); border-color: var(--brass); transform: translateY(1px); }
#orb { position: absolute; left: 0; top: 0; width: 76px; height: 76px; }
#orb svg { position: absolute; left: 0; top: 0; }
#head { position: absolute; left: 100px; top: 32px; }
#head .n { font-size: 22px; line-height: 1.1; }
#head .s { margin-top: 3px; font-family: var(--font-mono); font-size: 11px; letter-spacing: 0.1em; text-transform: uppercase; color: var(--muted); }
.card {
  position: absolute; top: 98px; width: 350px; height: 244px; padding: 16px 18px;
  background: var(--plinth); border: 1px solid var(--rule); border-radius: 14px; box-shadow: var(--shadow);
}
.card.done { border-color: var(--jade); }
#cardA { left: 40px; } #cardB { left: 410px; }
.chiprow { display: flex; justify-content: space-between; align-items: center; }
.chip { font-family: var(--font-mono); font-size: 10.5px; font-weight: 500; letter-spacing: 0.1em; text-transform: uppercase; padding: 4px 9px; border-radius: 999px; }
.chip.j { background: var(--jade-soft); color: var(--jade); }
.chip.b { background: rgba(168,123,40,0.14); color: var(--brass); }
.stat { font-family: var(--font-mono); font-size: 10.5px; letter-spacing: 0.1em; text-transform: uppercase; color: var(--muted); }
.card h4 { margin-top: 10px; font-size: 20px; line-height: 1.2; font-weight: 500; letter-spacing: -0.01em; }
.steps { margin-top: 10px; }
.step { display: flex; align-items: center; gap: 10px; height: 27px; font-size: 13.5px; font-weight: 500; color: var(--muted); }
.step .ic { position: relative; width: 16px; height: 16px; border-radius: 50%; border: 1.5px solid var(--rule-strong); flex: none; }
.step.running { color: var(--ink); }
.step.running .ic { border-color: var(--jade-soft); border-top-color: var(--jade); }
.step.done { color: var(--ink); }
.step.done .ic { background: var(--jade); border-color: var(--jade); }
.step.done .ic::after { content: ""; position: absolute; left: 4.5px; top: 2px; width: 4px; height: 7px; border: solid var(--plinth); border-width: 0 1.8px 1.8px 0; transform: rotate(40deg); }
.result { margin-top: 8px; padding: 9px 12px; border-radius: 10px; background: var(--jade-soft); font-size: 13px; line-height: 1.4; font-weight: 500; color: var(--ink); }
#pause {
  position: absolute; left: 40px; top: 360px; width: 720px; height: 62px; padding: 0 16px;
  display: flex; align-items: center; gap: 14px; background: var(--plinth); border: 1.5px solid var(--brass); border-radius: 16px; box-shadow: var(--shadow);
}
#pause .ring { position: relative; width: 38px; height: 38px; flex: none; }
#pause .ring > svg { position: absolute; inset: 0; }
#pause .ring .hand { position: absolute; inset: 0; display: grid; place-items: center; color: var(--brass); }
#pause .txt { flex: 1; }
#pause .t { font-size: 17px; line-height: 1.1; }
#pause .t .chip { margin-left: 8px; background: rgba(168,123,40,0.14); color: var(--brass); font-size: 10px; vertical-align: 2px; }
#pause .s { margin-top: 4px; font-size: 13px; color: var(--muted); }
.btn { height: 34px; padding: 0 16px; border-radius: 9px; display: grid; place-items: center; font-size: 13.5px; font-weight: 600; }
.btn.o { border: 1px solid var(--rule-strong); }
.btn.f { background: var(--jade); color: #FAF8F4; }
#label { position: absolute; right: 40px; top: 434px; font-family: var(--font-mono); font-size: 10.5px; letter-spacing: 0.12em; text-transform: uppercase; color: var(--muted); }
"""

GIF_JS = """
const E = id => document.getElementById(id);
const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x));
const seg = (p, a, b) => clamp((p - a) / (b - a));
const ease = x => x < 0.5 ? 4 * x * x * x : 1 - Math.pow(-2 * x + 2, 3) / 2;
const easeOut = x => 1 - Math.pow(1 - x, 3);
const TEXT = "Check weather in Work Chrome, summarize my notes";
const STEPS = [
  ['a1', 0.60, 0.68], ['a2', 0.68, 0.76], ['a3', 0.76, 0.84],
  ['b1', 0.62, 0.70], ['b2', 0.70, 0.79], ['b3', 0.79, 0.87],
];
function setFrame(p, fade) {
  E('stage').style.opacity = 1 - fade;
  const sIn = easeOut(seg(p, 0, 0.10)), sOut = ease(seg(p, 0.46, 0.60));
  const strip = E('strip');
  strip.style.opacity = sIn * (1 - sOut);
  strip.style.transform = 'translateY(' + ((1 - sIn) * 18 - sOut * 22) + 'px) scale(' + (1 - sOut * 0.04) + ')';
  strip.classList.toggle('sent', p > 0.40 && p < 0.52);
  const n = Math.floor(TEXT.length * seg(p, 0.12, 0.38));
  E('txt').textContent = TEXT.slice(0, n);
  E('caret').style.opacity = (p < 0.46 && Math.floor(p * 36) % 2 === 0) ? 1 : 0;
  const down = p > 0.05 && p < 0.14;
  E('k1').classList.toggle('down', down); E('k2').classList.toggle('down', down);

  const g = ease(seg(p, 0.44, 0.62));
  const x0 = 70 + 50, y0 = 232, cx = 210, cy = 96, x1 = 62, y1 = 50;
  const ox = (1 - g) * (1 - g) * x0 + 2 * (1 - g) * g * cx + g * g * x1;
  const oy = (1 - g) * (1 - g) * y0 + 2 * (1 - g) * g * cy + g * g * y1;
  const sc = (1 - 0.22 * g) * (1 + 0.025 * Math.sin(p * 40));
  const orb = E('orb');
  orb.style.opacity = sIn;
  orb.style.transform = 'translate(' + (ox - 38) + 'px,' + (oy - 38) + 'px) scale(' + sc + ')';

  const hin = seg(p, 0.58, 0.68);
  E('head').style.opacity = hin;
  E('s1').style.display = p < 0.9 ? 'block' : 'none';
  E('s2').style.display = p < 0.9 ? 'none' : 'block';

  const aIn = easeOut(seg(p, 0.54, 0.66)), bIn = easeOut(seg(p, 0.57, 0.69));
  E('cardA').style.opacity = aIn; E('cardA').style.transform = 'translateY(' + ((1 - aIn) * 24) + 'px)';
  E('cardB').style.opacity = bIn; E('cardB').style.transform = 'translateY(' + ((1 - bIn) * 24) + 'px)';

  for (const [id, a, b] of STEPS) {
    const el = E(id);
    el.className = 'step ' + (p >= b ? 'done' : (p >= a ? 'running' : ''));
    el.firstElementChild.style.transform = p >= a && p < b ? 'rotate(' + (p * 2400) + 'deg)' : 'none';
  }
  E('resA').style.opacity = seg(p, 0.84, 0.90); E('resB').style.opacity = seg(p, 0.87, 0.93);
  const dA = p >= 0.90, dB = p >= 0.93;
  E('cardA').classList.toggle('done', dA); E('cardB').classList.toggle('done', dB);
  E('statA').textContent = dA ? 'Done' : (p >= 0.58 ? 'Working' : '');
  E('statB').textContent = dB ? 'Done' : (p >= 0.60 ? 'Working' : '');

  const pIn = easeOut(seg(p, 0.90, 1.0));
  const pause = E('pause');
  pause.style.opacity = pIn; pause.style.transform = 'translateY(' + ((1 - pIn) * 30) + 'px)';
  E('arc').setAttribute('stroke-dashoffset', 88 * 0.35 * seg(p, 0.92, 1.0));
}
"""


def html_gif() -> str:
    body = fill(
        """
<div class="stage" id="stage">
  %%GRAT%%
  <div id="strip">
    <div id="typed"><span id="txt"></span><span id="caret"></span></div>
    <div class="keys"><span class="keycap" id="k1">%%OPTION%%</span><span class="keycap" id="k2">Space</span></div>
  </div>
  <div id="orb">%%ORB%%</div>
  <div id="head"><div class="n serif">OxEarth</div>
    <div class="s" id="s1">Working in the background</div><div class="s" id="s2" style="display:none">Waiting for your okay</div></div>

  <div class="card" id="cardA">
    <div class="chiprow"><span class="chip j">Work Chrome</span><span class="stat" id="statA"></span></div>
    <h4 class="serif">Check San Francisco weather</h4>
    <div class="steps">
      <div class="step" id="a1"><span class="ic"></span>Open Chrome (Work profile)</div>
      <div class="step" id="a2"><span class="ic"></span>Search today&rsquo;s weather</div>
      <div class="step" id="a3"><span class="ic"></span>Read the forecast</div>
    </div>
    <div class="result" id="resA">Mostly sunny with a light coastal breeze.</div>
  </div>

  <div class="card" id="cardB">
    <div class="chiprow"><span class="chip b">Apple Notes</span><span class="stat" id="statB"></span></div>
    <h4 class="serif">Summarize today&rsquo;s notes</h4>
    <div class="steps">
      <div class="step" id="b1"><span class="ic"></span>Open Apple Notes</div>
      <div class="step" id="b2"><span class="ic"></span>Read today&rsquo;s notes</div>
      <div class="step" id="b3"><span class="ic"></span>Write a short summary</div>
    </div>
    <div class="result" id="resB">Summary saved to a new note.</div>
  </div>

  <div id="pause">
    <div class="ring">
      <svg width="38" height="38" viewBox="0 0 38 38" fill="none"><circle cx="19" cy="19" r="14" stroke="var(--rule)" stroke-width="3"/>
        <circle id="arc" cx="19" cy="19" r="14" stroke="var(--brass)" stroke-width="3" stroke-linecap="round" stroke-dasharray="88" stroke-dashoffset="0" transform="rotate(-90 19 19)"/></svg>
      <div class="hand">%%HAND%%</div>
    </div>
    <div class="txt"><div class="t serif">Approval Pause<span class="chip">Confirm</span></div><div class="s">Send the summary draft in Mail?</div></div>
    <div class="btn o">Cancel</div><div class="btn f">Allow Now</div>
  </div>
  <div id="label">Illustrated preview</div>
</div>""",
        GRAT=graticule(800, 460, 400, 230, radii=(120, 210, 310, 420, 560)),
        OPTION=OPTION_KEY,
        ORB=orb_svg("gif-orb", 76, ring=True),
        HAND=icon("pause", 20),
    )
    return doc(body, GIF_CSS, theme="light", script=GIF_JS)


# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------

def launch_browser(p: Playwright) -> Browser:
    """Prefer the installed Chrome; fall back to Playwright's bundled Chromium."""
    try:
        return p.chromium.launch(channel="chrome", headless=True)
    except Exception as exc:  # noqa: BLE001
        print(f"  (Chrome channel unavailable: {str(exc).splitlines()[0]}; using bundled Chromium)")
        return p.chromium.launch(headless=True)


def load_page(browser: Browser, html: str, width: int, height: int, scale: int) -> Page:
    page = browser.new_page(viewport={"width": width, "height": height}, device_scale_factor=scale)
    try:
        page.set_content(html, wait_until="networkidle")
    except Exception:  # noqa: BLE001 - offline font CDN must not block rendering
        page.set_content(html, wait_until="load")
    ok = page.evaluate(
        """async (probes) => {
            await Promise.all(probes.map(p => document.fonts.load(p, 'OxEarth Talk to your Mac 0123')));
            await document.fonts.ready;
            return probes.map(p => document.fonts.check(p));
        }""",
        FONT_PROBES,
    )
    if not all(ok):
        print("  ! Google Fonts did not fully load; using serif/sans fallbacks for this asset")
    return page


def render_png(browser: Browser, html: str, out: Path, width: int, height: int, scale: int = 2, transparent: bool = False) -> None:
    page = load_page(browser, html, width, height, scale)
    try:
        page.screenshot(path=str(out), omit_background=transparent)
    finally:
        page.close()


def render_hook_gif(browser: Browser, out_gif: Path) -> None:
    frames_dir = ASSETS_DIR / "_gif_frames"
    shutil.rmtree(frames_dir, ignore_errors=True)
    frames_dir.mkdir(parents=True)

    timeline: list[tuple[float, float]] = [(i / (GIF_FRAMES - 1), 0.0) for i in range(GIF_FRAMES)]
    timeline += [(1.0, 0.0)] * GIF_HOLD
    timeline += [(1.0, (i + 1) / (GIF_FADE + 1)) for i in range(GIF_FADE)]

    page = load_page(browser, html_gif(), 800, 460, 1)
    cache: dict[tuple[float, float], str] = {}
    frame_paths: list[str] = []
    try:
        for p_val, fade in timeline:
            key = (round(p_val, 5), round(fade, 5))
            if key not in cache:
                path = frames_dir / f"frame_{len(cache):02d}.png"
                page.evaluate("([p, f]) => setFrame(p, f)", [p_val, fade])
                page.screenshot(path=str(path))
                cache[key] = str(path)
            frame_paths.append(cache[key])
    finally:
        page.close()

    cmd = ["swift", str(PACK_GIF_SWIFT), str(out_gif), str(GIF_DELAY), *frame_paths]
    res = subprocess.run(cmd, capture_output=True, text=True, check=False)
    shutil.rmtree(frames_dir, ignore_errors=True)
    if res.returncode != 0:
        raise RuntimeError(f"pack_gif.swift failed:\n{res.stderr}\n{res.stdout}")


# name -> (html builder, CSS width, CSS height, device scale, transparent)
PNG_JOBS: dict[str, tuple[str, Callable[[], str], int, int, int, bool]] = {
    "logo-light": ("oxearth-logo-light.png", lambda: html_logo(False), 960, 240, 2, True),
    "logo-dark": ("oxearth-logo-dark.png", lambda: html_logo(True), 960, 240, 2, True),
    "hero-light": ("oxearth-hero-light.png", lambda: html_hero(False), 1280, 680, 2, False),
    "hero-dark": ("oxearth-hero-dark.png", lambda: html_hero(True), 1280, 680, 2, False),
    "how": ("oxearth-how-it-works.png", html_how_it_works, 1280, 680, 2, False),
    "capabilities": ("oxearth-capabilities.png", html_capabilities, 1280, 680, 2, False),
    "privacy": ("oxearth-privacy-flow.png", html_privacy, 1280, 640, 2, False),
    "compare": ("oxearth-compare.png", html_compare, 1280, 460, 2, False),
    "og": ("oxearth-og.png", html_og, 1280, 640, 1, False),
}
GIF_NAME = "oxearth-hook-demo.gif"


def image_size(path: Path) -> tuple[int, int]:
    head = path.read_bytes()[:32]
    if head[:8] == b"\x89PNG\r\n\x1a\n":
        return struct.unpack(">II", head[16:24])
    if head[:3] == b"GIF":
        return struct.unpack("<HH", head[6:10])
    raise ValueError(f"Unsupported image: {path}")


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Render OxEarth brand and README visuals.")
    parser.add_argument(
        "--only",
        nargs="+",
        choices=[*PNG_JOBS, "gif"],
        help="Render only these assets (default: all).",
    )
    args = parser.parse_args(argv)
    wanted = set(args.only) if args.only else {*PNG_JOBS, "gif"}

    if not ASSETS_DIR.is_dir():
        ASSETS_DIR.mkdir(parents=True)
    results: list[tuple[str, int, int, int, bool]] = []
    print("Rendering OxEarth visuals into assets/ ...")
    with sync_playwright() as p:
        browser = launch_browser(p)
        try:
            for key, (name, build, w, h, scale, transparent) in PNG_JOBS.items():
                if key not in wanted:
                    continue
                out = ASSETS_DIR / name
                render_png(browser, build(), out, w, h, scale=scale, transparent=transparent)
                results.append((name, w * scale, h * scale, out.stat().st_size, True))
                print(f"  ✓ {name}")
            if "gif" in wanted:
                out = ASSETS_DIR / GIF_NAME
                render_hook_gif(browser, out)
                results.append((GIF_NAME, 800, 460, out.stat().st_size, out.stat().st_size <= GIF_MAX_BYTES))
                print(f"  ✓ {GIF_NAME}")
        finally:
            browser.close()

    failures = 0
    print("\nVerification")
    for name, ew, eh, size, size_ok in results:
        aw, ah = image_size(ASSETS_DIR / name)
        ok = (aw, ah) == (ew, eh) and size_ok
        failures += 0 if ok else 1
        print(f"  {'OK ' if ok else 'BAD'} {name:28s} {aw}x{ah}  {size / 1024:7.1f} KB")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
