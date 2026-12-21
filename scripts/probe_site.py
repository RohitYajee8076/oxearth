#!/usr/bin/env python3
"""Deterministic, zero-blind-spot verification harness for OxEarth's static site.

Verifies:
1. Deterministic SHA-256 content hash of website/public/.
2. Hard leak blacklist scanner across all text assets + CSS root overflow check
   (personal/private traces, issue numbers, internal class names, stale 0.2.0
   and Control+Space references, and AI-slop wording).
3. Static contract checks: direct .dmg download CTA in the navbar, hero, and
   install section, real brand marks in the comparison, the six native SwiftUI
   screenshots, Cabinet Grotesk loading, CSP hashes, ids, and a11y basics.
4. 9-Viewport x 4-Route x 2-Theme live Chromium matrix (360/390/640/768/1024/
   1280/1440 plus 320 and 1920 extremes):
   - Zero console errors, page errors, or failed/404 network requests
   - Document horizontal overflow check
   - Per-element getBoundingClientRect() clipping check
   - Heading / nav / button / window-title truncation check
   - Image integrity & aspect-ratio distortion/crop check (<= 8%)
   - Canonical URL and Open Graph title/image metadata check
   - WCAG 2.2 computed contrast check in both Light and Dusk themes
   - Live .dmg CTA, comparison brand-mark, typography, obsidian-band, and
     semantic table reflow checks
5. Interactive UX, ARIA roving-tabindex, native <dialog>, mobile drawer,
   live ResizeObserver SVG flight-path update, theme persistence, and Dusk image swap checks.
6. Live preview server smoke check (byte-for-byte match with website/public/).
7. Optional Retina (2x) visual review PNG exporter (--screenshots-dir).

Exit code 0 ONLY when every automated check has 0 failures; otherwise 1.
"""

from __future__ import annotations

import argparse
import base64
import functools
import hashlib
import http.server
import json
import os
import re
import socketserver
import subprocess
import sys
import threading
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from html.parser import HTMLParser
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

# ---------------------------------------------------------------------------
# Constants & Hard Veto Specifications
# ---------------------------------------------------------------------------

TEXT_EXTENSIONS = {".html", ".js", ".css", ".txt", ".xml", ".svg", ".sh"}
IGNORED_FILES = {".DS_Store", "Thumbs.db"}

VIEWPORTS: List[Tuple[int, int]] = [
    (320, 568),
    (360, 740),
    (390, 844),
    (640, 900),
    (768, 1024),
    (1024, 768),
    (1280, 800),
    (1440, 900),
    (1920, 1080),
]

ROUTES: List[str] = ["/", "/trust/", "/benchmarks/", "/vs/"]
THEMES: List[str] = ["light", "dusk"]

DMG_URL = "https://github.com/RohitYajee8076/oxearth/releases/latest/download/OxEarth-0.3.0-arm64.dmg"
DMG_LABEL = "Download for Mac (.dmg)"
DMG_SUBLABEL = "Apple Silicon · macOS 14+ · v0.3.0 · Free & MIT"
CLI_COMMAND = "curl -fsSL https://rohityajee8076.github.io/oxearth/install.sh | sh"
FREEFALL_PATH_D = "M6 4 L44 15 C55 18 62 28 62 38 C62 52 51 62 38 62 C27 62 18 55 15 45 Z"
OPENAI_PATH_PREFIX = "M22.2819 9.8211"
REQUIRED_ASSETS = [
    "assets/oxearth-popover-light.png",
    "assets/oxearth-popover-dark.png",
    "assets/oxearth-confirm-light.png",
    "assets/oxearth-confirm-dark.png",
    "assets/oxearth-onboarding-light.png",
    "assets/oxearth-onboarding-dark.png",
]
# Routes that must render the head-to-head comparison with real brand marks.
BRAND_ROUTES = {"/", "/vs/"}
# Hosts the production Content-Security-Policy and the pages may reference.
ALLOWED_EXTERNAL_HOSTS = {
    "api.fontshare.com",
    "cdn.fontshare.com",
    "fonts.googleapis.com",
    "fonts.gstatic.com",
    "github.com",
    "openai.com",
    "freefall.run",
    "rohityajee8076.github.io",
    "schema.org",
    "opensource.org",
    "www.w3.org",
}

# Case-insensitive forbidden leak patterns (prompt + Section 4.1 hard vetoes).
# Issue numbers use negative hex lookahead so 6-digit CSS hex colors such as
# #141A1F never trigger false positives.
LEAK_PATTERNS: List[Tuple[str, re.Pattern[str]]] = [
    # Generic local-machine / personal-path / private-host traces
    ("Absolute home path", re.compile(r"(?:/Users/[A-Za-z0-9._-]+/|/home/[A-Za-z0-9._-]+/|C:\\\\Users\\\\)", re.IGNORECASE)),
    ("Internal staging gateway URL", re.compile(r"https?://[a-z0-9.-]*(?:-staging|\.internal)\.", re.IGNORECASE)),
    ("Personal email address", re.compile(r"[\w.+-]+@(?:gmail|outlook|yahoo|hotmail|icloud)\.com", re.IGNORECASE)),
    # Stale release version and the retired shortcut
    ("Stale version 0.2.0", re.compile(r"\bv?0\.2\.0\b")),
    ("Retired shortcut", re.compile(r"\u2303\s*Space|\bControl\s*[-+]\s*Space\b|\bCtrl\s*[-+]\s*Space\b|\^Space", re.IGNORECASE)),
    # Bare issue numbers such as #135 or #141 (hex colors never match: a letter always follows)
    ("GitHub issue number", re.compile(r"(?<![\w&/#\-])#[0-9]{2,4}(?![\w;])")),
    ("AXInspector", re.compile(r"\baxinspector\b", re.IGNORECASE)),
    # AI-slop clichés
    (
        "AI-slop cliché",
        re.compile(
            r"\b(?:delv(?:e|es|ed|ing)|unleash(?:es|ed|ing)?|revolutioni[sz](?:e|es|ed|ing)"
            r"|cutting[-\s]edge|game[-\s]chang(?:er|ers|ing)|supercharg(?:e|es|ed|ing)"
            r"|seamless(?:ly)?|next[-\s]gen(?:eration)?|state[-\s]of[-\s]the[-\s]art"
            r"|reimagin(?:e|es|ed|ing)|empower(?:s|ed|ing)?|elevat(?:e|es|ed|ing)"
            r"|leverag(?:e|es|ed|ing))\b",
            re.IGNORECASE,
        ),
    ),
    # Generic competitor issue-tracker callouts & jabs
    ("GitHub issue callout", re.compile(r"\bissue\s*#[0-9]{2,5}\b", re.IGNORECASE)),
    ("GitHub tracker jab", re.compile(r"\bgithub\s+tracker\b", re.IGNORECASE)),
    ("Unbuilt issue jab", re.compile(r"\bunbuilt\s+open\s+issue\b", re.IGNORECASE)),
    ("Silent ok=true", re.compile(r"silent\s+ok\s*=\s*true", re.IGNORECASE)),
    # Internal code / protocol / OS identifiers & marketing slop
    ("Local State", re.compile(r"\blocal\s+state\b", re.IGNORECASE)),
    ("AXValue", re.compile(r"\baxvalue\b", re.IGNORECASE)),
    ("cdp fill", re.compile(r"\bcdp\s+fill\b", re.IGNORECASE)),
    ("cdp_goto", re.compile(r"\bcdp_goto\b", re.IGNORECASE)),
    ("cdp_attach", re.compile(r"\bcdp_attach\b", re.IGNORECASE)),
    (r"\bCDP\b", re.compile(r"\bcdp\b", re.IGNORECASE)),
    ("FrameGate", re.compile(r"\bframegate\b", re.IGNORECASE)),
    ("SCStream", re.compile(r"\bscstream\b", re.IGNORECASE)),
    ("SafetyGate", re.compile(r"\bsafetygate\b", re.IGNORECASE)),
    ("SecretRedactor", re.compile(r"\bsecretredactor\b", re.IGNORECASE)),
    ("SecureFieldMask", re.compile(r"\bsecurefieldmask\b", re.IGNORECASE)),
    ("AXSecureTextField", re.compile(r"\baxsecuretextfield\b", re.IGNORECASE)),
    (r"local-identity\.sh", re.compile(r"local-identity\.sh", re.IGNORECASE)),
    ("NSWorkspace", re.compile(r"\bnsworkspace\b", re.IGNORECASE)),
    ("Cryptex", re.compile(r"\bcryptex\b", re.IGNORECASE)),
    ("LaunchServices", re.compile(r"\blaunchservices\b", re.IGNORECASE)),
    ("CoreServices", re.compile(r"\bcoreservices\b", re.IGNORECASE)),
    ("owner_token", re.compile(r"\bowner_token\b", re.IGNORECASE)),
    ("client_nonce", re.compile(r"\bclient_nonce\b", re.IGNORECASE)),
    ("ticket_nonce", re.compile(r"\bticket_nonce\b", re.IGNORECASE)),
    ("frame_hash", re.compile(r"\bframe_hash\b", re.IGNORECASE)),
    ("untrusted_learned_habits", re.compile(r"\buntrusted_learned_habits\b", re.IGNORECASE)),
    ("untrusted_tool_output", re.compile(r"\buntrusted_tool_output\b", re.IGNORECASE)),
    ("wake=on_diff", re.compile(r"wake\s*=\s*on_diff", re.IGNORECASE)),
    ("FLAGSHIP MOAT", re.compile(r"flagship\s+moat", re.IGNORECASE)),
    ("unfair advantage", re.compile(r"unfair\s+advantage", re.IGNORECASE)),
    (r"0\.5\s*s\s*async", re.compile(r"0\.5\s*s\s*async", re.IGNORECASE)),
    (r"0\.5\s*s\s*TTL", re.compile(r"0\.5\s*s\s*ttl\b", re.IGNORECASE)),
    ("ok=true", re.compile(r"ok\s*=\s*true", re.IGNORECASE)),
    ("Six-Clock", re.compile(r"six[-\s]clock", re.IGNORECASE)),
    ("BGRA", re.compile(r"\bbgra\b", re.IGNORECASE)),
    ("excludingApplications", re.compile(r"\bexcludingapplications\b", re.IGNORECASE)),
    ("validate_destination_url", re.compile(r"\bvalidate_destination_url\b", re.IGNORECASE)),
    ("close code 1008", re.compile(r"close\s+code\s+1008\b", re.IGNORECASE)),
    ("Local user home path", re.compile(r"/(?:Users|home)/[\w.-]+/", re.IGNORECASE)),
]

ROOT_SELECTOR_RE = re.compile(
    r"^(?:html|body|:root)(?:\[[^\]]+\]|:(?:root|light|dark|where\([^)]*\)|is\([^)]*\)))*$",
    re.IGNORECASE,
)
OVERFLOW_X_FORBIDDEN_RE = re.compile(r"\boverflow-x\s*:\s*(clip|hidden)\b", re.IGNORECASE)


@dataclass
class Failure:
    category: str
    location: str
    detail: str


@dataclass
class ProbeReport:
    build_sha256: str = ""
    file_count: int = 0
    total_bytes: int = 0
    browser_channel: str = ""
    matrix_checks_run: int = 0
    interactive_checks_run: int = 0
    screenshots_saved: List[str] = field(default_factory=list)
    failures: List[Failure] = field(default_factory=list)

    def fail(self, category: str, location: str, detail: str) -> None:
        self.failures.append(Failure(category=category, location=location, detail=detail))


# ---------------------------------------------------------------------------
# 1. Deterministic SHA-256 Content Hash
# ---------------------------------------------------------------------------

def iter_site_files(site_dir: Path) -> List[Path]:
    files: List[Path] = []
    for root, dirs, filenames in os.walk(site_dir):
        dirs.sort()
        for name in sorted(filenames):
            if name in IGNORED_FILES:
                continue
            full = Path(root) / name
            if full.is_file():
                files.append(full)
    files.sort(key=lambda p: p.relative_to(site_dir).as_posix())
    return files


def compute_site_hash(site_dir: Path) -> Tuple[str, int, int]:
    hasher = hashlib.sha256()
    files = iter_site_files(site_dir)
    total_bytes = 0
    for path in files:
        rel = path.relative_to(site_dir).as_posix().encode("utf-8")
        data = path.read_bytes()
        total_bytes += len(data)
        hasher.update(rel)
        hasher.update(b"\x00")
        hasher.update(str(len(data)).encode("ascii"))
        hasher.update(b"\x00")
        hasher.update(data)
        hasher.update(b"\n")
    return hasher.hexdigest(), len(files), total_bytes


# ---------------------------------------------------------------------------
# 2. Hard Leak Blacklist & CSS Root Overflow Scanner
# ---------------------------------------------------------------------------

def _strip_css_comments_preserve_lines(css: str) -> str:
    return re.sub(
        r"/\*.*?\*/",
        lambda m: "\n" * m.group(0).count("\n"),
        css,
        flags=re.DOTALL,
    )


def _scan_css_blocks_for_root_overflow(
    css: str, base_line: int, rel_path: str, report: ProbeReport
) -> None:
    """Recursively parse CSS blocks (including @media/@supports/@layer) to
    detect html or body declarations using overflow-x: clip|hidden."""
    i = 0
    n = len(css)
    while i < n:
        # Find next '{' or ';'
        start = i
        brace_pos = -1
        while i < n:
            ch = css[i]
            if ch in ("'", '"'):
                quote = ch
                i += 1
                while i < n and css[i] != quote:
                    if css[i] == "\\":
                        i += 1
                    i += 1
            elif ch == "{":
                brace_pos = i
                break
            elif ch == ";":
                start = i + 1
            i += 1

        if brace_pos == -1:
            break

        header = css[start:brace_pos].strip()
        # Match balancing '}'
        depth = 1
        j = brace_pos + 1
        while j < n and depth > 0:
            ch = css[j]
            if ch in ("'", '"'):
                quote = ch
                j += 1
                while j < n and css[j] != quote:
                    if css[j] == "\\":
                        j += 1
                    j += 1
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
            j += 1

        body = css[brace_pos + 1 : j - 1]
        body_start_line = base_line + css.count("\n", 0, brace_pos + 1)

        if header.startswith("@"):
            lower_h = header.lower()
            if not (lower_h.startswith("@keyframes") or lower_h.startswith("@-webkit-keyframes") or lower_h.startswith("@font-face")):
                _scan_css_blocks_for_root_overflow(body, body_start_line, rel_path, report)
        else:
            selectors = [re.sub(r"\s+", " ", s.strip()) for s in header.split(",") if s.strip()]
            matched_roots = [s for s in selectors if ROOT_SELECTOR_RE.match(s)]
            if matched_roots:
                for m in OVERFLOW_X_FORBIDDEN_RE.finditer(body):
                    line_no = body_start_line + body.count("\n", 0, m.start())
                    report.fail(
                        "CSS_ROOT_OVERFLOW",
                        f"{rel_path}:{line_no}",
                        f"Forbidden root overflow rule on ({', '.join(matched_roots)}): `{m.group(0)}`",
                    )

        i = j


def run_leak_and_css_scan(site_dir: Path, report: ProbeReport) -> None:
    files = iter_site_files(site_dir)
    for path in files:
        if path.suffix.lower() not in TEXT_EXTENSIONS:
            continue
        rel_path = path.relative_to(site_dir).as_posix()
        text = path.read_text(encoding="utf-8", errors="replace")
        lines = text.splitlines()

        for label, pattern in LEAK_PATTERNS:
            for match in pattern.finditer(text):
                line_no = text.count("\n", 0, match.start()) + 1
                snippet = lines[line_no - 1].strip() if 0 <= line_no - 1 < len(lines) else match.group(0)
                if len(snippet) > 120:
                    snippet = snippet[:117] + "..."
                report.fail(
                    "LEAK_BLACKLIST",
                    f"{rel_path}:{line_no}",
                    f"Matched forbidden pattern [{label}] (`{match.group(0)}`) -> {snippet}",
                )

        if path.suffix.lower() == ".css":
            stripped = _strip_css_comments_preserve_lines(text)
            _scan_css_blocks_for_root_overflow(stripped, 1, rel_path, report)


# ---------------------------------------------------------------------------
# Local Static ThreadingHTTPServer
# ---------------------------------------------------------------------------

class QuietStaticHandler(http.server.SimpleHTTPRequestHandler):
    extensions_map = {
        **http.server.SimpleHTTPRequestHandler.extensions_map,
        ".svg": "image/svg+xml",
        ".woff2": "font/woff2",
        ".woff": "font/woff",
        ".json": "application/json",
        ".js": "application/javascript; charset=utf-8",
        ".css": "text/css; charset=utf-8",
        ".html": "text/html; charset=utf-8",
        ".txt": "text/plain; charset=utf-8",
        ".xml": "application/xml; charset=utf-8",
    }

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        return

    def list_directory(self, path: Any) -> Any:
        self.send_error(404, "Directory listing disabled (missing index.html)")
        return None


class ReusableThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def start_static_server(site_dir: Path) -> Tuple[ReusableThreadingHTTPServer, threading.Thread, str]:
    handler_cls = functools.partial(QuietStaticHandler, directory=str(site_dir))
    server = ReusableThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
    thread.start()
    return server, thread, f"http://127.0.0.1:{port}"


# ---------------------------------------------------------------------------
# In-Browser Audit JavaScript (Geometry, Truncation, Images, WCAG Contrast)
# ---------------------------------------------------------------------------

PAGE_AUDIT_JS = r"""
() => {
  const vw = window.innerWidth;
  const vh = window.innerHeight;
  const docScrollWidth = document.documentElement.scrollWidth;
  const htmlOverflowX = getComputedStyle(document.documentElement).overflowX;
  const bodyOverflowX = getComputedStyle(document.body).overflowX;

  function describeEl(el) {
    let s = el.tagName.toLowerCase();
    if (el.id) s += '#' + el.id;
    const cls = typeof el.className === 'string'
      ? el.className.trim().split(/\s+/).filter(Boolean).slice(0, 2)
      : [];
    if (cls.length) s += '.' + cls.join('.');
    const txt = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 48);
    return txt ? `${s} ("${txt}")` : s;
  }

  function isHiddenByAncestors(el) {
    let cur = el;
    while (cur && cur.nodeType === 1) {
      if (cur.hasAttribute('hidden')) return true;
      if (cur.tagName === 'DIALOG' && !cur.open) return true;
      const cs = getComputedStyle(cur);
      if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity) === 0) {
        return true;
      }
      cur = cur.parentElement;
    }
    return false;
  }

  function isVisuallyHiddenSkip(el) {
    if (el.matches('.skip-link, .skip, .sr-only, .visually-hidden') && document.activeElement !== el) {
      return true;
    }
    return false;
  }

  function isInsideAriaHiddenSvg(el) {
    let cur = el;
    while (cur && cur.nodeType === 1) {
      if (cur.tagName.toLowerCase() === 'svg' && cur.getAttribute('aria-hidden') === 'true') {
        return true;
      }
      cur = cur.parentElement;
    }
    return false;
  }

  function isSvgInternalGeometry(el) {
    if (!el.namespaceURI || el.namespaceURI !== 'http://www.w3.org/2000/svg') return false;
    return el.tagName.toLowerCase() !== 'svg';
  }

  function isInsideHorizontallyScrollableContainer(el) {
    let cur = el.parentElement;
    while (cur && cur !== document.body && cur !== document.documentElement) {
      const ox = getComputedStyle(cur).overflowX;
      if (ox === 'auto' || ox === 'scroll') {
        return true;
      }
      cur = cur.parentElement;
    }
    return false;
  }

  // --- 1. Per-element getBoundingClientRect() Clipping Check ---
  const clipped = [];
  const allEls = document.querySelectorAll('body *');
  for (const el of allEls) {
    if (isSvgInternalGeometry(el)) continue;
    if (isInsideAriaHiddenSvg(el)) continue;
    if (isVisuallyHiddenSkip(el)) continue;
    if (isHiddenByAncestors(el)) continue;
    if (isInsideHorizontallyScrollableContainer(el)) continue;

    const rect = el.getBoundingClientRect();
    if (rect.width < 0.5 || rect.height < 0.5) continue;

    if (rect.right > vw + 1.5 || rect.left < -1.5) {
      clipped.push({
        el: describeEl(el),
        left: Number(rect.left.toFixed(1)),
        right: Number(rect.right.toFixed(1)),
        width: Number(rect.width.toFixed(1)),
        vw,
      });
    }
  }

  // --- 2. Text Truncation Check ---
  const truncated = [];
  const truncSelector = [
    'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
    'nav a', 'header a', '.nav a', '.nav-links a', '.mobile-nav a',
    'button', '[role="button"]', '[role="tab"]', 'a.btn', 'a[class*="btn"]', '.cta',
    '.sim-win-title', '.win-title', '.window-title', '.workspace-title', '.stage-title',
    '#ws-title', '[class*="win-title"]', '[class*="window-title"]', '[data-window-title]'
  ].join(', ');
  const seenTrunc = new Set();
  for (const el of document.querySelectorAll(truncSelector)) {
    if (seenTrunc.has(el)) continue;
    seenTrunc.add(el);
    if (isVisuallyHiddenSkip(el)) continue;
    if (isHiddenByAncestors(el)) continue;
    const rect = el.getBoundingClientRect();
    if (rect.width < 1 || rect.height < 1) continue;
    if (el.clientWidth > 0 && el.scrollWidth > el.clientWidth + 2) {
      truncated.push({
        el: describeEl(el),
        scrollWidth: el.scrollWidth,
        clientWidth: el.clientWidth,
      });
    }
  }

  // --- 3. Image Integrity & Aspect-Ratio Check ---
  const imageIssues = [];
  for (const img of document.querySelectorAll('img')) {
    const src = img.getAttribute('src') || img.currentSrc || '(no src)';
    if (!img.complete || img.naturalWidth === 0 || img.naturalHeight === 0) {
      imageIssues.push({
        src,
        issue: `broken image (complete=${img.complete}, natural=${img.naturalWidth}x${img.naturalHeight})`,
      });
      continue;
    }
    if (isHiddenByAncestors(img)) continue;
    const rect = img.getBoundingClientRect();
    if (rect.width < 1 || rect.height < 1) continue;

    const cs = getComputedStyle(img);
    const objectFit = cs.objectFit || 'fill';
    // object-fit: contain / scale-down draws the full uncropped bitmap at natural ratio.
    if (objectFit !== 'contain' && objectFit !== 'scale-down') {
      const natRatio = img.naturalWidth / img.naturalHeight;
      const renRatio = rect.width / rect.height;
      const diffPct = Math.abs(renRatio - natRatio) / natRatio;
      if (diffPct > 0.08) {
        imageIssues.push({
          src,
          issue: `aspect mismatch ${(diffPct * 100).toFixed(1)}% (object-fit=${objectFit}, natural=${img.naturalWidth}x${img.naturalHeight} [${natRatio.toFixed(2)}], rendered=${rect.width.toFixed(0)}x${rect.height.toFixed(0)} [${renRatio.toFixed(2)}])`,
        });
      }
    }
  }

  // --- 4. WCAG 2.2 Computed Contrast Sampler ---
  function parseRgba(str) {
    if (!str) return null;
    const m = str.match(/rgba?\(\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)(?:\s*,\s*([\d.]+))?\s*\)/i);
    if (!m) return null;
    return {
      r: parseFloat(m[1]),
      g: parseFloat(m[2]),
      b: parseFloat(m[3]),
      a: m[4] === undefined ? 1 : parseFloat(m[4]),
    };
  }

  function extractGradientColors(bgImage) {
    if (!bgImage || bgImage === 'none' || !bgImage.includes('gradient')) return [];
    const matches = bgImage.match(/rgba?\([^)]+\)/gi) || [];
    return matches.map(parseRgba).filter(Boolean);
  }

  function composite(fg, bg) {
    const a = fg.a;
    return {
      r: fg.r * a + bg.r * (1 - a),
      g: fg.g * a + bg.g * (1 - a),
      b: fg.b * a + bg.b * (1 - a),
      a: 1,
    };
  }

  function relLuminance(c) {
    const chan = [c.r, c.g, c.b].map(v => {
      const s = Math.max(0, Math.min(255, v)) / 255;
      return s <= 0.04045 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
    });
    return 0.2126 * chan[0] + 0.7152 * chan[1] + 0.0722 * chan[2];
  }

  function contrastRatio(c1, c2) {
    const l1 = relLuminance(c1);
    const l2 = relLuminance(c2);
    return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05);
  }

  function resolveEffectiveBackground(el) {
    const chain = [];
    let cur = el;
    while (cur && cur.nodeType === 1) {
      chain.push(cur);
      cur = cur.parentElement;
    }
    chain.reverse(); // root -> el

    let bg = { r: 255, g: 255, b: 255, a: 1 };
    for (const node of chain) {
      const cs = getComputedStyle(node);
      const nodeOpacity = Math.max(0, Math.min(1, parseFloat(cs.opacity) || 1));
      const c = parseRgba(cs.backgroundColor);
      if (c && c.a > 0) {
        bg = composite({ r: c.r, g: c.g, b: c.b, a: c.a * nodeOpacity }, bg);
      }
      // Also composite solid/semi-opaque linear/radial background gradients
      // (skip background-clip: text gradients which color foreground text instead).
      const bgClip = cs.backgroundClip || cs.webkitBackgroundClip || '';
      if (bgClip !== 'text') {
        const gColors = extractGradientColors(cs.backgroundImage);
        if (gColors.length > 0) {
          const avg = gColors.reduce(
            (acc, gc) => ({
              r: acc.r + gc.r / gColors.length,
              g: acc.g + gc.g / gColors.length,
              b: acc.b + gc.b / gColors.length,
              a: acc.a + gc.a / gColors.length,
            }),
            { r: 0, g: 0, b: 0, a: 0 }
          );
          if (avg.a > 0) {
            bg = composite({ r: avg.r, g: avg.g, b: avg.b, a: avg.a * nodeOpacity }, bg);
          }
        }
      }
    }
    return bg;
  }

  const contrastSelector = [
    'h1', 'h2', 'p',
    '.nav a', 'nav a',
    '.btn-primary', '.btn-emerald', '.btn-ink', '.cta-primary', '[data-primary-cta]',
    'main a.btn', 'main button.btn',
    'table th', 'table td'
  ].join(', ');

  const contrastIssues = [];
  const seenContrast = new Set();
  for (const el of document.querySelectorAll(contrastSelector)) {
    if (seenContrast.has(el)) continue;
    seenContrast.add(el);
    if (isVisuallyHiddenSkip(el)) continue;
    if (isHiddenByAncestors(el)) continue;
    if (el.matches(':disabled, [aria-disabled="true"]')) continue;
    const text = (el.innerText || '').trim();
    if (!text) continue;
    const rect = el.getBoundingClientRect();
    if (rect.width < 1 || rect.height < 1) continue;

    const cs = getComputedStyle(el);
    let fg = parseRgba(cs.color);
    const fillCol = parseRgba(cs.webkitTextFillColor);
    const bgClip = cs.backgroundClip || cs.webkitBackgroundClip || '';
    if (fillCol && fillCol.a === 0 && bgClip === 'text') {
      const gColors = extractGradientColors(cs.backgroundImage);
      if (gColors.length > 0) {
        fg = gColors[0];
      }
    }
    if (!fg) continue;

    const bg = resolveEffectiveBackground(el);
    const elOpacity = Math.max(0, Math.min(1, parseFloat(cs.opacity) || 1));
    const effectiveFg = composite({ r: fg.r, g: fg.g, b: fg.b, a: fg.a * elOpacity }, bg);
    const ratio = contrastRatio(effectiveFg, bg);

    const fontSize = parseFloat(cs.fontSize) || 16;
    const fontWeight = parseInt(cs.fontWeight, 10) || 400;
    const isLarge = fontSize >= 24 || (fontSize >= 18.66 && fontWeight >= 700);
    const required = isLarge ? 3.0 : 4.5;

    if (ratio < required) {
      contrastIssues.push({
        el: describeEl(el),
        ratio: Number(ratio.toFixed(2)),
        required,
        fontSize: Number(fontSize.toFixed(1)),
        fontWeight,
        fg: `rgb(${Math.round(effectiveFg.r)},${Math.round(effectiveFg.g)},${Math.round(effectiveFg.b)})`,
        bg: `rgb(${Math.round(bg.r)},${Math.round(bg.g)},${Math.round(bg.b)})`,
      });
    }
  }

  return {
    vw,
    vh,
    docScrollWidth,
    htmlOverflowX,
    bodyOverflowX,
    clipped,
    truncated,
    imageIssues,
    contrastIssues,
  };
}
"""


# ---------------------------------------------------------------------------
# Browser Helpers
# ---------------------------------------------------------------------------

def launch_browser(playwright_obj: Any) -> Tuple[Any, str]:
    try:
        browser = playwright_obj.chromium.launch(channel="chrome", headless=True)
        return browser, "chrome"
    except Exception:
        browser = playwright_obj.chromium.launch(headless=True)
        return browser, "chromium (default fallback)"


def wait_for_page_ready(page: Any) -> None:
    page.evaluate(
        """async () => {
            if (document.fonts && document.fonts.ready) {
                try { await document.fonts.ready; } catch (_) {}
            }
            const imgs = Array.from(document.querySelectorAll('img'));
            for (const img of imgs) {
                if (img.loading === 'lazy' && !img.complete) {
                    img.loading = 'eager';
                }
            }
            await Promise.all(imgs.map(img => {
                if (img.complete) return Promise.resolve();
                return new Promise(resolve => {
                    const done = () => resolve();
                    img.addEventListener('load', done, { once: true });
                    img.addEventListener('error', done, { once: true });
                    setTimeout(done, 4000);
                });
            }));
        }"""
    )
    page.wait_for_timeout(200)


def find_mobile_nav_button(page: Any) -> Optional[Any]:
    """Locate the disclosure mobile nav trigger button on small viewports."""
    candidates = page.locator(
        "#mobile-nav-btn, #btn-mobile-nav, "
        "nav button[aria-controls], header button[aria-controls], "
        "button.nav-toggle, button.menu-toggle, button[data-nav-toggle]"
    )
    count = candidates.count()
    for idx in range(count):
        btn = candidates.nth(idx)
        is_theme = btn.evaluate("el => el.hasAttribute('data-theme-toggle')")
        if is_theme:
            continue
        return btn
    return None


def switch_theme_to_dusk(page: Any) -> Tuple[bool, str]:
    """Switch page theme to dusk via [data-theme-toggle]. If the toggle lives
    inside a mobile drawer, open and close the drawer cleanly around the click."""
    toggle = page.locator("[data-theme-toggle]").first
    if toggle.count() == 0:
        page.evaluate("document.documentElement.setAttribute('data-theme', 'dusk')")
        page.wait_for_timeout(380)
        wait_for_page_ready(page)
        return False, "Missing [data-theme-toggle] button on page"

    opened_drawer = False
    if not toggle.is_visible():
        nav_btn = find_mobile_nav_button(page)
        if nav_btn is not None and nav_btn.is_visible():
            nav_btn.click()
            page.wait_for_timeout(150)
            opened_drawer = True

    if not toggle.is_visible():
        page.evaluate("document.documentElement.setAttribute('data-theme', 'dusk')")
        page.wait_for_timeout(380)
        wait_for_page_ready(page)
        return False, "[data-theme-toggle] is not visible or clickable"

    toggle.click()
    if opened_drawer:
        page.keyboard.press("Escape")
    # Wait past CSS color/background transition duration (e.g. 0.28s) and wait
    # for any theme-swapped dark-mode images (data-dark-src) to finish loading.
    page.wait_for_timeout(380)
    wait_for_page_ready(page)

    active = page.evaluate("document.documentElement.getAttribute('data-theme')")
    if active != "dusk":
        page.evaluate("document.documentElement.setAttribute('data-theme', 'dusk')")
        page.wait_for_timeout(380)
        wait_for_page_ready(page)
        return False, f"Clicking [data-theme-toggle] left data-theme={active!r} instead of 'dusk'"
    return True, ""


# ---------------------------------------------------------------------------
# 3. 7-Viewport x 4-Route x 2-Theme Matrix
# ---------------------------------------------------------------------------

def _check_page_metadata(page: Any, route: str, loc: str, report: ProbeReport) -> None:
    for selector, attr, expected in (
        ('link[rel="canonical"]', "href", f"https://rohityajee8076.github.io/oxearth{route}"),
        ('meta[property="og:title"]', "content", page.title()),
        ('meta[property="og:image"]', "content", "https://rohityajee8076.github.io/oxearth/assets/oxearth-og.png"),
    ):
        values = page.locator(f"head {selector}").evaluate_all(
            "(nodes, attr) => nodes.map(node => node.getAttribute(attr))", attr
        )
        if not expected or values != [expected]:
            report.fail("SEO_METADATA", loc, f"Expected one {selector} with {attr}={expected!r}, got {values!r}")


SITE_CONTRACT_JS = r"""
(cfg) => {
  const isVisible = (el) => {
    const r = el.getBoundingClientRect();
    const cs = getComputedStyle(el);
    return r.width > 0.5 && r.height > 0.5 && cs.display !== 'none' && cs.visibility !== 'hidden';
  };
  const parse = (str) => {
    const m = (str || '').match(/rgba?\(\s*([\d.]+)[ ,]+([\d.]+)[ ,]+([\d.]+)(?:[ ,/]+([\d.]+))?\s*\)/i);
    return m ? { r: +m[1], g: +m[2], b: +m[3], a: m[4] === undefined ? 1 : +m[4] } : null;
  };
  const lum = (c) => {
    const f = [c.r, c.g, c.b].map(v => { const s = v / 255; return s <= 0.04045 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4); });
    return 0.2126 * f[0] + 0.7152 * f[1] + 0.0722 * f[2];
  };
  const effectiveBg = (el) => {
    const chain = [];
    for (let cur = el; cur && cur.nodeType === 1; cur = cur.parentElement) chain.push(cur);
    chain.reverse();
    let bg = { r: 255, g: 255, b: 255 };
    for (const node of chain) {
      const c = parse(getComputedStyle(node).backgroundColor);
      if (c && c.a > 0) bg = { r: c.r * c.a + bg.r * (1 - c.a), g: c.g * c.a + bg.g * (1 - c.a), b: c.b * c.a + bg.b * (1 - c.a) };
    }
    return bg;
  };
  const ratio = (a, b) => { const l1 = lum(a), l2 = lum(b); return (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05); };
  const squash = (s) => (s || '').replace(/\s+/g, ' ').trim();

  // --- .dmg download CTAs ---
  const dmgLinks = Array.from(document.querySelectorAll('a[href]')).filter(a => a.getAttribute('href') === cfg.dmgUrl);
  const dmg = dmgLinks.map(a => {
    const zone = a.closest('header') ? 'header'
      : a.closest('.hero') ? 'hero'
      : a.closest('#install') ? 'install'
      : a.closest('main') ? 'main' : 'other';
    const apple = a.querySelector('svg.apple-mark path');
    const sr = a.getBoundingClientRect();
    const cs = getComputedStyle(a);
    return {
      zone,
      visible: isVisible(a),
      innerText: squash(a.innerText),
      textContent: squash(a.textContent),
      hasApple: Boolean(apple),
      appleVisible: apple ? isVisible(a.querySelector('svg.apple-mark')) : false,
      height: sr.height,
      bg: cs.backgroundColor,
      color: cs.color,
    };
  });

  // --- Brand marks ---
  const brandInfo = [];
  for (const svg of document.querySelectorAll('svg[data-brand]')) {
    const brand = svg.getAttribute('data-brand');
    const r = svg.getBoundingClientRect();
    const entry = {
      brand,
      visible: isVisible(svg) && r.width >= 20 && r.height >= 20,
      width: r.width,
      height: r.height,
      zone: svg.closest('thead') ? 'thead' : svg.closest('.brand-card') ? 'card' : svg.closest('.editorial-col') ? 'pick' : svg.closest('header, footer') ? 'chrome' : 'other',
      ok: true,
      issue: '',
    };
    const paths = Array.from(svg.querySelectorAll('path'));
    if (brand === 'freefall') {
      const drop = paths.find(p => (p.getAttribute('d') || '').trim() === cfg.freefallD);
      const gradient = document.getElementById('ffg');
      const stops = gradient ? Array.from(gradient.querySelectorAll('stop')).map(s => (s.getAttribute('stop-color') || '').toLowerCase()) : [];
      if (!drop) { entry.ok = false; entry.issue = 'missing canopy droplet path'; }
      else if ((drop.getAttribute('fill') || '') !== 'url(#ffg)') { entry.ok = false; entry.issue = 'droplet fill is not url(#ffg)'; }
      else if (JSON.stringify(stops) !== JSON.stringify(['#ff9a6a', '#ff6a35', '#e8532b'])) { entry.ok = false; entry.issue = 'ffg stops are ' + stops.join('>'); }
      else if (!svg.querySelector('ellipse')) { entry.ok = false; entry.issue = 'missing highlight ellipse'; }
    } else if (brand === 'openai') {
      const blossom = paths.find(p => (p.getAttribute('d') || '').startsWith(cfg.openaiPrefix));
      if (!blossom) { entry.ok = false; entry.issue = 'missing blossom path'; }
      else if ((svg.getAttribute('fill') || '') !== 'currentColor') { entry.ok = false; entry.issue = 'fill is not currentColor'; }
      else {
        const fill = parse(getComputedStyle(blossom).fill);
        const c = ratio(fill || { r: 0, g: 0, b: 0 }, effectiveBg(svg));
        entry.contrast = Number(c.toFixed(2));
        if (entry.visible && c < 3) { entry.ok = false; entry.issue = 'blossom contrast ' + c.toFixed(2) + ':1 < 3:1'; }
      }
    } else if (brand === 'oxearth') {
      const orb = svg.querySelector('circle[fill="url(#oxg)"]');
      const ring = paths.some(p => (p.getAttribute('stroke') || '') === 'url(#oxr)');
      const g1 = document.getElementById('oxg');
      const stops = g1 ? Array.from(g1.querySelectorAll('stop')).map(s => (s.getAttribute('stop-color') || '').toLowerCase()) : [];
      if (!orb) { entry.ok = false; entry.issue = 'missing orb disc'; }
      else if (!stops.includes('#16805b') || !stops.includes('#2864aa')) { entry.ok = false; entry.issue = 'oxg stops are ' + stops.join('>'); }
      else if (!ring) { entry.ok = false; entry.issue = 'missing gold meridian ring'; }
    }
    brandInfo.push(entry);
  }

  // --- Typography, palette, bands ---
  const h1 = document.querySelector('main h1');
  const h1cs = h1 ? getComputedStyle(h1) : null;
  const fs = h1cs ? parseFloat(h1cs.fontSize) : 0;
  const ls = h1cs && h1cs.letterSpacing !== 'normal' ? parseFloat(h1cs.letterSpacing) : 0;
  const body = getComputedStyle(document.body);
  const obsidian = document.querySelector('.band-obsidian');
  const obsBg = obsidian ? parse(getComputedStyle(obsidian).backgroundColor) : null;
  const companion = document.getElementById('companion');
  const compBg = companion ? parse(getComputedStyle(companion).backgroundColor) : null;
  const flow = Array.from(document.querySelectorAll('#workflow [data-step]')).map(li => ({
    step: li.getAttribute('data-step'),
    visible: isVisible(li),
    num: squash(li.querySelector('.flow-num') ? li.querySelector('.flow-num').textContent : ''),
  }));

  // --- Semantic reflow of the comparison / data tables ---
  const tables = Array.from(document.querySelectorAll('table.ledger-table')).map(t => {
    const row = t.querySelector('tbody tr');
    return {
      rowDisplay: row ? getComputedStyle(row).display : null,
      tableDisplay: getComputedStyle(t).display,
      hasRoles: t.getAttribute('role') === 'table' && Boolean(row && row.getAttribute('role') === 'row'),
      labels: Array.from(t.querySelectorAll('tbody td')).every(td => td.hasAttribute('data-label')),
    };
  });

  return {
    vw: window.innerWidth,
    theme: document.documentElement.getAttribute('data-theme'),
    dmg,
    brandInfo,
    h1: h1cs ? {
      family: h1cs.fontFamily,
      fontSize: fs,
      letterSpacingEm: fs ? ls / fs : 0,
      cabinetLoaded: document.fonts ? document.fonts.check('800 40px "Cabinet Grotesk"') : false,
    } : null,
    bodyBg: body.backgroundColor,
    obsBg: obsBg ? [obsBg.r, obsBg.g, obsBg.b, obsBg.a] : null,
    compBg: compBg ? [compBg.r, compBg.g, compBg.b, compBg.a] : null,
    flow,
    tables,
    hasThemeToggle: document.querySelectorAll('[data-theme-toggle]').length,
    text: document.body.innerText,
  };
}
"""


def _check_site_contract(page: Any, route: str, theme: str, vw: int, loc: str, report: ProbeReport) -> None:
    data = page.evaluate(
        SITE_CONTRACT_JS,
        {"dmgUrl": DMG_URL, "freefallD": FREEFALL_PATH_D, "openaiPrefix": OPENAI_PATH_PREFIX},
    )

    # Exactly one theme toggle so the toggle is always reachable.
    if data["hasThemeToggle"] != 1:
        report.fail("THEME_TOGGLE", loc, f"Expected exactly one [data-theme-toggle], found {data['hasThemeToggle']}")

    # Direct .dmg download CTA: navbar everywhere; hero + install on the home page.
    zones = {d["zone"] for d in data["dmg"]}
    required_zones = {"header"} | ({"hero", "install"} if route == "/" else set())
    if route == "/vs/":
        required_zones |= {"main"}
    missing = required_zones - zones
    if missing:
        report.fail("DMG_CTA", loc, f"Missing .dmg download link in zone(s): {sorted(missing)} (found {sorted(zones)})")
    for d in data["dmg"]:
        if not d["visible"]:
            report.fail("DMG_CTA", loc, f"{d['zone']} .dmg button is not visible")
            continue
        if not d["hasApple"] or not d["appleVisible"]:
            report.fail("DMG_CTA", loc, f"{d['zone']} .dmg button is missing a visible Apple logo SVG")
        if DMG_LABEL not in d["textContent"]:
            report.fail("DMG_CTA", loc, f"{d['zone']} .dmg button accessible text lacks {DMG_LABEL!r}: {d['textContent']!r}")
        if DMG_SUBLABEL not in d["textContent"]:
            report.fail("DMG_CTA", loc, f"{d['zone']} .dmg button lacks sublabel {DMG_SUBLABEL!r}: {d['textContent']!r}")
        # The sublabel and full label are visible above the mobile breakpoint, except the compact navbar chip.
        if vw >= 640 or d["zone"] != "header":
            if DMG_LABEL not in d["innerText"] or DMG_SUBLABEL not in d["innerText"]:
                report.fail(
                    "DMG_CTA",
                    loc,
                    f"{d['zone']} .dmg button does not visibly show label + sublabel at {vw}px: {d['innerText']!r}",
                )
        elif "Download" not in d["innerText"]:
            report.fail("DMG_CTA", loc, f"Compact navbar .dmg button lost its visible 'Download' label: {d['innerText']!r}")
        if d["height"] < 38:
            report.fail("DMG_CTA", loc, f"{d['zone']} .dmg button is only {d['height']:.0f}px tall")

    # Copyable terminal command beside the download on the home page.
    if route == "/":
        copy_cmds = page.locator("[data-copy]").evaluate_all("els => els.map(e => e.getAttribute('data-copy'))")
        if copy_cmds.count(CLI_COMMAND) < 2:
            report.fail("CLI_TAB", loc, f"Expected the copyable {CLI_COMMAND!r} in hero and install, found {copy_cmds.count(CLI_COMMAND)}")

    # Real brand marks in comparison headers and cards.
    if route in BRAND_ROUTES:
        for brand in ("oxearth", "freefall", "openai"):
            marks = [m for m in data["brandInfo"] if m["brand"] == brand]
            for m in marks:
                if not m["ok"]:
                    report.fail("BRAND_MARK", loc, f"{brand} mark ({m['zone']}) invalid: {m['issue']}")
            cards = [m for m in marks if m["zone"] in ("card", "pick") and m["visible"]]
            if not cards:
                report.fail("BRAND_MARK", loc, f"No visible {brand} brand mark in the comparison cards")
            if vw >= 640:
                heads = [m for m in marks if m["zone"] == "thead" and m["visible"]]
                if not heads:
                    report.fail("BRAND_MARK", loc, f"No visible {brand} brand mark in the comparison table header")

    # Typography + palette
    h1 = data["h1"]
    if h1 is None:
        report.fail("TYPOGRAPHY", loc, "Missing <h1> in <main>")
    else:
        if not h1["family"].lower().startswith('"cabinet grotesk"'):
            report.fail("TYPOGRAPHY", loc, f"<h1> font stack does not lead with Cabinet Grotesk: {h1['family']}")
        if not h1["cabinetLoaded"]:
            report.fail("TYPOGRAPHY", loc, "Cabinet Grotesk did not load from the Fontshare CDN (document.fonts.check is false)")
        if abs(h1["letterSpacingEm"] - (-0.035)) > 0.003:
            report.fail("TYPOGRAPHY", loc, f"<h1> letter-spacing is {h1['letterSpacingEm']:.4f}em, expected -0.035em")

    if theme == "light":
        if data["bodyBg"] != "rgb(250, 249, 246)":
            report.fail("PALETTE", loc, f"Light page background is {data['bodyBg']}, expected studio white #FAF9F6")
        if route == "/" and data["obsBg"] and [round(x) for x in data["obsBg"][:3]] != [11, 12, 14]:
            report.fail("PALETTE", loc, f"Obsidian band is rgb{tuple(round(x) for x in data['obsBg'][:3])}, expected #0B0C0E")
    if route == "/":
        if not data["compBg"] or sum(data["compBg"][:3]) > 60:
            report.fail("PALETTE", loc, f"#companion is not a full-bleed obsidian band: {data['compBg']}")
        steps = [f["step"] for f in data["flow"]]
        nums = [f["num"] for f in data["flow"]]
        if steps != ["01", "02", "03", "04", "05"] or nums != steps:
            report.fail("WORKFLOW", loc, f"Expected numbered workflow 01-05, got steps={steps} numerals={nums}")
        if not all(f["visible"] for f in data["flow"]):
            report.fail("WORKFLOW", loc, "A numbered workflow row is not visible")

    # Visible copy contract
    text = data["text"]
    if route == "/":
        if "⌥Space" not in text:
            report.fail("COPY", loc, "Home page does not mention ⌥Space")
        for needle in ("Right Option", "Hey Earth", "Esc×2", "quit"):
            if needle not in text:
                report.fail("COPY", loc, f"Home page does not mention {needle!r}")
        for needle in (
            "Cursor-free", "Chrome & Edge", "Parallel tasks", "Zero-token", "MCP tools",
            "password blackout", "Guide mode", "Bring any model",
        ):
            if needle.lower() not in text.lower():
                report.fail("COPY", loc, f"Home page is missing the v0.3.0 highlight {needle!r}")
        for provider in ("Gemini", "OpenAI", "Claude", "DeepSeek", "Ollama", "offline speech"):
            if provider.lower() not in text.lower():
                report.fail("COPY", loc, f"Home page does not list provider/speech option {provider!r}")

    # Semantic table reflow
    for table in data["tables"]:
        if not table["hasRoles"] or not table["labels"]:
            report.fail("TABLE_REFLOW", loc, "Table lost its ARIA roles or per-cell data-label attributes")
        stacked = vw < 640
        if stacked and table["rowDisplay"] != "block":
            report.fail("TABLE_REFLOW", loc, f"Rows should reflow to blocks below 640px, got display={table['rowDisplay']}")
        if not stacked and table["rowDisplay"] != "table-row":
            report.fail("TABLE_REFLOW", loc, f"Rows should be real table rows at {vw}px, got display={table['rowDisplay']}")


def run_matrix_checks(browser: Any, base_url: str, report: ProbeReport) -> None:
    for vw, vh in VIEWPORTS:
        context = browser.new_context(viewport={"width": vw, "height": vh})
        page = context.new_page()

        console_errors: List[str] = []
        page_errors: List[str] = []
        net_errors: List[str] = []
        collecting = False

        def on_console(msg: Any) -> None:
            if collecting and msg.type == "error":
                console_errors.append(msg.text)

        def on_pageerror(err: Any) -> None:
            if collecting:
                page_errors.append(str(err))

        def on_requestfailed(req: Any) -> None:
            if collecting:
                net_errors.append(f"FAILED {req.method} {req.url} ({req.failure})")

        def on_response(resp: Any) -> None:
            if collecting and resp.status >= 400:
                net_errors.append(f"HTTP {resp.status} {resp.url}")

        page.on("console", on_console)
        page.on("pageerror", on_pageerror)
        page.on("requestfailed", on_requestfailed)
        page.on("response", on_response)

        try:
            for route in ROUTES:
                # Reset theme storage so every route starts clean in Light theme.
                collecting = False
                if page.url.startswith(base_url):
                    try:
                        page.evaluate("window.localStorage.clear()")
                    except Exception:
                        pass

                console_errors.clear()
                page_errors.clear()
                net_errors.clear()
                collecting = True

                url = f"{base_url}{route}"
                page.goto(url, wait_until="load", timeout=20000)
                wait_for_page_ready(page)

                for theme in THEMES:
                    loc = f"{route} @ {vw}x{vh} [{theme}]"
                    report.matrix_checks_run += 1

                    if theme == "dusk":
                        ok, err_msg = switch_theme_to_dusk(page)
                        if not ok:
                            report.fail("THEME_TOGGLE", loc, err_msg)
                    else:
                        _check_page_metadata(page, route, loc, report)

                    _check_site_contract(page, route, theme, vw, loc, report)

                    # Flush network / runtime error buckets
                    for err in console_errors:
                        report.fail("CONSOLE_ERROR", loc, err)
                    for err in page_errors:
                        report.fail("PAGE_ERROR", loc, err)
                    for err in net_errors:
                        report.fail("NETWORK_ERROR", loc, err)
                    console_errors.clear()
                    page_errors.clear()
                    net_errors.clear()

                    res = page.evaluate(PAGE_AUDIT_JS)

                    # Root overflow-x computed check
                    if res["htmlOverflowX"] in ("clip", "hidden"):
                        report.fail(
                            "ROOT_OVERFLOW_CSS",
                            loc,
                            f"Computed html overflow-x is '{res['htmlOverflowX']}' (masks layout overflow)",
                        )
                    if res["bodyOverflowX"] in ("clip", "hidden"):
                        report.fail(
                            "ROOT_OVERFLOW_CSS",
                            loc,
                            f"Computed body overflow-x is '{res['bodyOverflowX']}' (masks layout overflow)",
                        )

                    # Document horizontal overflow
                    if res["docScrollWidth"] > res["vw"] + 1:
                        report.fail(
                            "DOC_OVERFLOW",
                            loc,
                            f"documentElement.scrollWidth ({res['docScrollWidth']}px) > innerWidth ({res['vw']}px) + 1",
                        )

                    # Per-element clipping
                    clipped = res["clipped"]
                    if clipped:
                        sample = clipped[:6]
                        summary = "; ".join(
                            f"{c['el']} [left={c['left']}, right={c['right']} > vw={c['vw']}]"
                            for c in sample
                        )
                        extra = f" (+{len(clipped) - len(sample)} more)" if len(clipped) > len(sample) else ""
                        report.fail(
                            "ELEMENT_CLIPPING",
                            loc,
                            f"{len(clipped)} element(s) extend outside viewport: {summary}{extra}",
                        )

                    # Text truncation
                    truncated = res["truncated"]
                    if truncated:
                        sample = truncated[:6]
                        summary = "; ".join(
                            f"{t['el']} [scrollWidth={t['scrollWidth']} > clientWidth={t['clientWidth']}]"
                            for t in sample
                        )
                        extra = f" (+{len(truncated) - len(sample)} more)" if len(truncated) > len(sample) else ""
                        report.fail(
                            "TEXT_TRUNCATION",
                            loc,
                            f"{len(truncated)} truncated control/heading(s): {summary}{extra}",
                        )

                    # Image integrity & aspect ratio
                    for img_err in res["imageIssues"]:
                        report.fail(
                            "IMAGE_INTEGRITY",
                            loc,
                            f"{img_err['src']}: {img_err['issue']}",
                        )

                    # WCAG Contrast
                    contrast_issues = res["contrastIssues"]
                    if contrast_issues:
                        sample = contrast_issues[:6]
                        summary = "; ".join(
                            f"{c['el']} ratio={c['ratio']}:1 < {c['required']}:1 "
                            f"(fg={c['fg']} on bg={c['bg']}, {c['fontSize']}px w{c['fontWeight']})"
                            for c in sample
                        )
                        extra = (
                            f" (+{len(contrast_issues) - len(sample)} more)"
                            if len(contrast_issues) > len(sample)
                            else ""
                        )
                        report.fail(
                            "WCAG_CONTRAST",
                            loc,
                            f"{len(contrast_issues)} contrast failure(s): {summary}{extra}",
                        )

                collecting = False
        finally:
            context.close()


# ---------------------------------------------------------------------------
# 4. Interactive UX, ARIA & Live-Resize Checks
# ---------------------------------------------------------------------------

def _check_mobile_nav_drawer(browser: Any, base_url: str, vw: int, vh: int, report: ProbeReport) -> None:
    loc = f"/ @ {vw}x{vh} [mobile-nav]"
    report.interactive_checks_run += 1
    context = browser.new_context(viewport={"width": vw, "height": vh})
    page = context.new_page()
    try:
        page.goto(f"{base_url}/", wait_until="load", timeout=20000)
        wait_for_page_ready(page)

        btn = find_mobile_nav_button(page)
        if btn is None or not btn.is_visible():
            report.fail(
                "MOBILE_NAV",
                loc,
                "Mobile nav toggle button not found or not visible at mobile width",
            )
            return

        init_exp = btn.get_attribute("aria-expanded")
        if init_exp != "false":
            report.fail(
                "MOBILE_NAV",
                loc,
                f"Expected initial aria-expanded='false' on mobile nav button, got {init_exp!r}",
            )

        controls_id = btn.get_attribute("aria-controls")
        btn.click()
        page.wait_for_timeout(200)

        after_exp = btn.get_attribute("aria-expanded")
        if after_exp != "true":
            report.fail(
                "MOBILE_NAV",
                loc,
                f"After click, expected aria-expanded='true', got {after_exp!r}",
            )

        drawer_info = page.evaluate(
            """(controlsId) => {
                const drawer = (controlsId && document.getElementById(controlsId))
                    || document.querySelector('#mobile-nav-drawer, #mobile-nav, .mobile-nav, [data-mobile-nav]');
                if (!drawer) return { exists: false };
                const cs = getComputedStyle(drawer);
                const r = drawer.getBoundingClientRect();
                const links = Array.from(drawer.querySelectorAll('a')).filter(a => {
                    const ar = a.getBoundingClientRect();
                    return ar.width > 0 && ar.height > 0;
                }).length;
                return {
                    exists: true,
                    visible: cs.display !== 'none' && cs.visibility !== 'hidden' && parseFloat(cs.opacity) > 0 && r.width > 0 && r.height > 0,
                    left: r.left,
                    right: r.right,
                    top: r.top,
                    bottom: r.bottom,
                    links,
                    vw: window.innerWidth,
                    vh: window.innerHeight,
                };
            }""",
            controls_id,
        )
        if not drawer_info.get("exists") or not drawer_info.get("visible"):
            report.fail("MOBILE_NAV", loc, "Clicking mobile nav toggle did not reveal a visible drawer")
        else:
            if (
                drawer_info["left"] < -1.5
                or drawer_info["right"] > drawer_info["vw"] + 1.5
                or drawer_info["top"] < -1.5
                or drawer_info["bottom"] > drawer_info["vh"] + 1.5
            ):
                report.fail(
                    "MOBILE_NAV",
                    loc,
                    f"Mobile nav drawer extends outside viewport: "
                    f"rect=({drawer_info['left']:.1f},{drawer_info['top']:.1f},"
                    f"{drawer_info['right']:.1f},{drawer_info['bottom']:.1f}) vs {vw}x{vh}",
                )
            if drawer_info["links"] < 1:
                report.fail("MOBILE_NAV", loc, "Open mobile nav drawer has 0 visible navigation links")

        # Press Escape -> closes and returns focus to toggle button
        page.keyboard.press("Escape")
        page.wait_for_timeout(200)

        close_state = page.evaluate(
            """(controlsId) => {
                const btn = document.querySelector(
                    controlsId
                        ? `button[aria-controls="${controlsId}"]`
                        : '#mobile-nav-btn, #btn-mobile-nav, nav button[aria-controls], header button[aria-controls], button.nav-toggle, button.menu-toggle, button[data-nav-toggle]'
                );
                const drawer = (controlsId && document.getElementById(controlsId))
                    || document.querySelector('#mobile-nav-drawer, #mobile-nav, .mobile-nav, [data-mobile-nav]');
                const drawerVisible = (() => {
                    if (!drawer || drawer.hasAttribute('hidden')) return false;
                    const cs = getComputedStyle(drawer);
                    const r = drawer.getBoundingClientRect();
                    return cs.display !== 'none' && cs.visibility !== 'hidden' && parseFloat(cs.opacity) > 0 && r.width > 0 && r.height > 0;
                })();
                return {
                    ariaExpanded: btn ? btn.getAttribute('aria-expanded') : null,
                    focusReturned: Boolean(btn && document.activeElement === btn),
                    activeEl: document.activeElement ? document.activeElement.tagName + '#' + (document.activeElement.id || '') : 'none',
                    drawerVisible,
                };
            }""",
            controls_id,
        )
        if close_state["ariaExpanded"] != "false" or close_state["drawerVisible"]:
            report.fail(
                "MOBILE_NAV",
                loc,
                f"Escape did not cleanly close mobile nav drawer "
                f"(aria-expanded={close_state['ariaExpanded']!r}, drawerVisible={close_state['drawerVisible']})",
            )
        if not close_state["focusReturned"]:
            report.fail(
                "MOBILE_NAV",
                loc,
                f"Escape did not return focus to mobile nav button (activeElement={close_state['activeEl']})",
            )
    finally:
        context.close()


def _check_tablist(
    page: Any,
    tablist_selector: str,
    tab_selector: str,
    label: str,
    loc: str,
    report: ProbeReport,
    expected_min_tabs: int = 2,
    badge_selector: Optional[str] = None,
) -> None:
    report.interactive_checks_run += 1
    tablist = page.locator(tablist_selector).first
    if tablist.count() == 0:
        report.fail("ARIA_TABLIST", f"{loc} [{label}]", f"No matching tablist found ({tablist_selector})")
        return

    tabs = tablist.locator(tab_selector)
    count = tabs.count()
    if count < expected_min_tabs:
        report.fail(
            "ARIA_TABLIST",
            f"{loc} [{label}]",
            f"Expected >= {expected_min_tabs} tabs in {label}, found {count}",
        )
        return

    first_tab = tabs.nth(0)
    first_tab.scroll_into_view_if_needed()
    first_tab.click()
    page.wait_for_timeout(120)

    state_after_click = tablist.evaluate(
        """(tl, sel) => {
            const items = Array.from(tl.querySelectorAll(sel));
            return items.map(el => ({
                selected: el.getAttribute('aria-selected'),
                tabindex: el.getAttribute('tabindex'),
                focused: document.activeElement === el,
            }));
        }""",
        tab_selector,
    )

    if state_after_click[0]["selected"] != "true":
        report.fail("ARIA_TABLIST", f"{loc} [{label}]", "Clicking tab 0 did not set aria-selected='true'")
    if state_after_click[0]["tabindex"] != "0":
        report.fail(
            "ARIA_TABLIST",
            f"{loc} [{label}]",
            f"Roving tabindex failed: active tab 0 has tabindex={state_after_click[0]['tabindex']!r} (expected '0')",
        )
    bad_inactive = [
        idx for idx, st in enumerate(state_after_click[1:], start=1) if st["tabindex"] != "-1"
    ]
    if bad_inactive:
        report.fail(
            "ARIA_TABLIST",
            f"{loc} [{label}]",
            f"Roving tabindex failed: inactive tab indices {bad_inactive} do not have tabindex='-1'",
        )

    badge_before = None
    if badge_selector:
        badge_el = page.locator(badge_selector).first
        if badge_el.count() == 0:
            report.fail("ARIA_TABLIST", f"{loc} [{label}]", f"Missing badge element {badge_selector}")
            return
        badge_before = (badge_el.inner_text() or "").strip()

    # Ensure focus is on tab 0 and press ArrowRight
    first_tab.focus()
    page.keyboard.press("ArrowRight")
    page.wait_for_timeout(150)

    state_after_arrow = tablist.evaluate(
        """(tl, sel) => {
            const items = Array.from(tl.querySelectorAll(sel));
            return items.map(el => ({
                selected: el.getAttribute('aria-selected'),
                tabindex: el.getAttribute('tabindex'),
                focused: document.activeElement === el,
            }));
        }""",
        tab_selector,
    )

    if not state_after_arrow[1]["focused"]:
        report.fail(
            "ARIA_TABLIST",
            f"{loc} [{label}]",
            "Pressing ArrowRight on tab 0 did not move keyboard focus to tab 1",
        )
    if state_after_arrow[1]["selected"] != "true" or state_after_arrow[0]["selected"] != "false":
        report.fail(
            "ARIA_TABLIST",
            f"{loc} [{label}]",
            f"Pressing ArrowRight did not update aria-selected (tab0={state_after_arrow[0]['selected']!r}, tab1={state_after_arrow[1]['selected']!r})",
        )
    if state_after_arrow[1]["tabindex"] != "0" or state_after_arrow[0]["tabindex"] != "-1":
        report.fail(
            "ARIA_TABLIST",
            f"{loc} [{label}]",
            f"Pressing ArrowRight did not update roving tabindex (tab0={state_after_arrow[0]['tabindex']!r}, tab1={state_after_arrow[1]['tabindex']!r})",
        )

    if badge_selector and badge_before is not None:
        badge_after = (page.locator(badge_selector).first.inner_text() or "").strip()
        if not badge_after or badge_after == badge_before:
            report.fail(
                "ARIA_TABLIST",
                f"{loc} [{label}]",
                f"Pressing ArrowRight did not update {badge_selector} (remained {badge_before!r})",
            )


def _check_confirm_dialog(page: Any, vw: int, vh: int, report: ProbeReport) -> None:
    loc = f"/ @ {vw}x{vh} [confirm-dialog]"
    report.interactive_checks_run += 1

    trigger = page.locator("#btn-trigger-confirm").first
    if trigger.count() == 0:
        report.fail("CONFIRM_DIALOG", loc, "Missing #btn-trigger-confirm trigger button")
        return

    trigger.scroll_into_view_if_needed()
    trigger.click()

    # Sample immediately (well within the ~500-600ms anti-misclick guard)
    immediate = page.evaluate(
        """() => {
            const dlg = document.querySelector('dialog[open]');
            const cancelBtn = document.getElementById('btn-confirm-cancel');
            const allowBtn = document.getElementById('btn-confirm-allow');
            const rect = dlg ? dlg.getBoundingClientRect() : null;
            return {
                hasOpenNativeDialog: Boolean(dlg),
                rect: rect ? {
                    top: rect.top, bottom: rect.bottom,
                    left: rect.left, right: rect.right,
                    width: rect.width, height: rect.height
                } : null,
                vw: window.innerWidth,
                vh: window.innerHeight,
                activeId: document.activeElement ? document.activeElement.id : null,
                activeTag: document.activeElement ? document.activeElement.tagName : null,
                hasCancel: Boolean(cancelBtn),
                hasAllow: Boolean(allowBtn),
                allowDisabledInitial: allowBtn ? Boolean(allowBtn.disabled) : null,
            };
        }"""
    )

    if not immediate["hasOpenNativeDialog"]:
        report.fail(
            "CONFIRM_DIALOG",
            loc,
            "Clicking #btn-trigger-confirm did not open a native <dialog open> element",
        )
        return

    r = immediate["rect"]
    if (
        not r
        or r["width"] < 1
        or r["height"] < 1
        or r["top"] < 0
        or r["bottom"] > immediate["vh"]
        or r["left"] < 0
        or r["right"] > immediate["vw"]
    ):
        report.fail(
            "CONFIRM_DIALOG",
            loc,
            f"<dialog> is not strictly inside viewport {vw}x{vh}: rect={r}",
        )

    if immediate["activeId"] != "btn-confirm-cancel":
        report.fail(
            "CONFIRM_DIALOG",
            loc,
            f"Initial focus is not on #btn-confirm-cancel (got {immediate['activeTag']}#{immediate['activeId']})",
        )

    if immediate["allowDisabledInitial"] is not True:
        report.fail(
            "CONFIRM_DIALOG",
            loc,
            f"#btn-confirm-allow did not start disabled for anti-misclick pause (disabled={immediate['allowDisabledInitial']!r})",
        )

    # Wait ~700ms so ~500-600ms anti-misclick pause completes
    page.wait_for_timeout(700)
    allow_disabled_after = page.evaluate(
        "() => { const b = document.getElementById('btn-confirm-allow'); return b ? Boolean(b.disabled) : null; }"
    )
    if allow_disabled_after is not False:
        report.fail(
            "CONFIRM_DIALOG",
            loc,
            f"#btn-confirm-allow stayed disabled after ~700ms anti-misclick pause (disabled={allow_disabled_after!r})",
        )

    # Press Escape -> dialog closes cleanly
    page.keyboard.press("Escape")
    page.wait_for_timeout(150)
    still_open = page.evaluate("() => Boolean(document.querySelector('dialog[open]'))")
    if still_open:
        report.fail("CONFIRM_DIALOG", loc, "Pressing Escape did not close the Confirm <dialog>")


def _check_live_resize_flight_svg(browser: Any, base_url: str, report: ProbeReport) -> None:
    loc = "/ @ 1280x800->768x1024 [live-resize]"
    report.interactive_checks_run += 1
    context = browser.new_context(viewport={"width": 1280, "height": 800})
    page = context.new_page()
    try:
        page.goto(f"{base_url}/", wait_until="load", timeout=20000)
        wait_for_page_ready(page)
        page.wait_for_timeout(300)

        read_svg_js = """() => {
            const svg = document.getElementById('flight-svg')
                || document.querySelector('svg.stage-flight-svg');
            const path = (svg && svg.querySelector('path'))
                || document.getElementById('stage-flight-path');
            if (!svg || !path) {
                return { found: false, hasExactId: Boolean(document.getElementById('flight-svg')) };
            }
            const stage = svg.closest('#stage-arena, #hero-parallel-stage, .hero-stage, .workspace-stage, [data-stage], .stage')
                || svg.parentElement;
            const pr = path.getBoundingClientRect();
            const sr = stage ? stage.getBoundingClientRect() : svg.getBoundingClientRect();
            return {
                found: true,
                hasExactId: svg.id === 'flight-svg',
                d: (path.getAttribute('d') || '').trim(),
                pathRect: { left: pr.left, right: pr.right, top: pr.top, bottom: pr.bottom, width: pr.width, height: pr.height },
                stageRect: { left: sr.left, right: sr.right, top: sr.top, bottom: sr.bottom, width: sr.width, height: sr.height },
                vw: window.innerWidth,
            };
        }"""

        before = page.evaluate(read_svg_js)
        if not before["found"]:
            report.fail("LIVE_RESIZE_SVG", loc, "Missing #flight-svg (and fallback flight SVG path) on /")
            return
        if not before["d"]:
            report.fail("LIVE_RESIZE_SVG", loc, "#flight-svg path has empty 'd' attribute at 1280x800")
            return

        # Live resize without reloading — tests ResizeObserver
        page.set_viewport_size({"width": 768, "height": 1024})
        page.wait_for_timeout(400)

        after = page.evaluate(read_svg_js)
        if not after["found"] or not after["d"]:
            report.fail("LIVE_RESIZE_SVG", loc, "#flight-svg path missing or empty after live resize to 768x1024")
            return

        if after["d"] == before["d"]:
            report.fail(
                "LIVE_RESIZE_SVG",
                loc,
                f"Flight SVG path 'd' did NOT recalculate on live resize (1280x800 -> 768x1024); stayed `{after['d']}`",
            )

        pr = after["pathRect"]
        sr = after["stageRect"]
        tol = 2.0
        if (
            pr["left"] < sr["left"] - tol
            or pr["right"] > sr["right"] + tol
            or pr["top"] < sr["top"] - tol
            or pr["bottom"] > sr["bottom"] + tol
            or pr["right"] > after["vw"] + tol
            or pr["left"] < -tol
        ):
            report.fail(
                "LIVE_RESIZE_SVG",
                loc,
                f"After live resize to 768x1024, flight SVG path overflows stage/viewport: "
                f"path=({pr['left']:.1f},{pr['top']:.1f},{pr['right']:.1f},{pr['bottom']:.1f}) "
                f"vs stage=({sr['left']:.1f},{sr['top']:.1f},{sr['right']:.1f},{sr['bottom']:.1f})",
            )
    finally:
        context.close()


def _check_theme_persistence(browser: Any, base_url: str, vw: int, vh: int, report: ProbeReport) -> None:
    loc = f"/ @ {vw}x{vh} [theme-toggle]"
    report.interactive_checks_run += 1
    context = browser.new_context(viewport={"width": vw, "height": vh})
    page = context.new_page()
    try:
        page.goto(f"{base_url}/", wait_until="load", timeout=20000)
        wait_for_page_ready(page)

        init_theme = page.evaluate("document.documentElement.getAttribute('data-theme')")
        if init_theme != "light":
            report.fail("THEME_PERSIST", loc, f"Expected default data-theme='light', got {init_theme!r}")

        ok, err_msg = switch_theme_to_dusk(page)
        if not ok:
            report.fail("THEME_PERSIST", loc, err_msg)
            return

        dark_image_sources = page.locator(".hero-popover-shot").evaluate_all(
            "(images) => images.map(img => img.complete && img.naturalWidth ? new URL(img.currentSrc).pathname : null)"
        )
        if dark_image_sources != ["/assets/oxearth-popover-dark.png"]:
            report.fail("THEME_IMAGE", loc, f"Dusk did not load oxearth-popover-dark.png: {dark_image_sources!r}")

        # Every themed screenshot on the page must swap to its dark twin and actually decode.
        swapped = page.locator("img[data-dark-src]").evaluate_all(
            """(images) => images.map(img => ({
                expected: img.getAttribute('data-dark-src'),
                actual: new URL(img.currentSrc || img.src, location.href).pathname,
                ok: img.complete && img.naturalWidth > 0,
            }))"""
        )
        dark_files = {item["actual"].lstrip("/") for item in swapped if item["ok"]}
        for asset in REQUIRED_ASSETS:
            if asset.endswith("-dark.png") and asset not in dark_files:
                report.fail("THEME_IMAGE", loc, f"Dusk never rendered {asset} (rendered: {sorted(dark_files)})")
        for item in swapped:
            if not item["ok"] or item["actual"].lstrip("/") != item["expected"]:
                report.fail("THEME_IMAGE", loc, f"Dusk image mismatch: expected {item['expected']}, got {item['actual']} (ok={item['ok']})")

        # Reload and confirm Dusk persists
        page.reload(wait_until="load", timeout=20000)
        wait_for_page_ready(page)
        persisted_dusk = page.evaluate("document.documentElement.getAttribute('data-theme')")
        if persisted_dusk != "dusk":
            report.fail(
                "THEME_PERSIST",
                loc,
                f"Dusk theme did not persist across reload (got data-theme={persisted_dusk!r})",
            )

        # Toggle back to light and confirm Light persists
        toggle = page.locator("[data-theme-toggle]").first
        opened_drawer = False
        if not toggle.is_visible():
            nav_btn = find_mobile_nav_button(page)
            if nav_btn is not None and nav_btn.is_visible():
                nav_btn.click()
                page.wait_for_timeout(150)
                opened_drawer = True
        toggle.click()
        if opened_drawer:
            page.keyboard.press("Escape")
        page.wait_for_timeout(200)

        back_light = page.evaluate("document.documentElement.getAttribute('data-theme')")
        if back_light != "light":
            report.fail(
                "THEME_PERSIST",
                loc,
                f"Second toggle click did not switch back to 'light' (got {back_light!r})",
            )

        page.reload(wait_until="load", timeout=20000)
        wait_for_page_ready(page)
        persisted_light = page.evaluate("document.documentElement.getAttribute('data-theme')")
        if persisted_light != "light":
            report.fail(
                "THEME_PERSIST",
                loc,
                f"Light theme did not persist across reload (got data-theme={persisted_light!r})",
            )
    finally:
        context.close()


def run_interactive_suite(browser: Any, base_url: str, report: ProbeReport) -> None:
    # 1. Mobile nav drawer at 360x740, 390x844 and 640x900
    for vw, vh in [(360, 740), (390, 844), (640, 900)]:
        _check_mobile_nav_drawer(browser, base_url, vw, vh, report)

    # 2. Scenario tabs, 7-state Orb tabs, and Confirm <dialog> across 1440x900, 1280x800, 390x844
    for vw, vh in [(1440, 900), (1280, 800), (390, 844)]:
        loc = f"/ @ {vw}x{vh}"
        context = browser.new_context(viewport={"width": vw, "height": vh})
        page = context.new_page()
        try:
            page.goto(f"{base_url}/", wait_until="load", timeout=20000)
            wait_for_page_ready(page)

            _check_tablist(
                page=page,
                tablist_selector='[role="tablist"]:has([data-scenario])',
                tab_selector='[role="tab"][data-scenario]',
                label="scenario-tabs",
                loc=loc,
                report=report,
                expected_min_tabs=2,
            )

            _check_tablist(
                page=page,
                tablist_selector='[role="tablist"]:has([data-orb-state])',
                tab_selector='[role="tab"][data-orb-state]',
                label="orb-7state-tabs",
                loc=loc,
                report=report,
                expected_min_tabs=7,
                badge_selector="#orb-state-badge",
            )

            if (vw, vh) in ((390, 844), (1440, 900)):
                _check_confirm_dialog(page, vw, vh, report)
        finally:
            context.close()

    # 3. Live ResizeObserver SVG flight path recalculation (1280x800 -> 768x1024)
    _check_live_resize_flight_svg(browser, base_url, report)

    # 4. Theme toggle & persistence (light <-> dusk) at desktop & mobile
    for vw, vh in [(1440, 900), (390, 844)]:
        _check_theme_persistence(browser, base_url, vw, vh, report)


# ---------------------------------------------------------------------------
# 5. Visual Review Retina Screenshot Exporter
# ---------------------------------------------------------------------------

def export_screenshots(browser: Any, base_url: str, out_dir: Path, report: ProbeReport) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)

    # (filename, route, width, height, theme, full_page, open_confirm)
    shots: List[Tuple[str, str, int, int, str, bool, bool]] = [
        ("home-light-1440.png", "/", 1440, 900, "light", False, False),
        ("home-light-1440-full.png", "/", 1440, 900, "light", True, False),
        ("home-dusk-1440.png", "/", 1440, 900, "dusk", False, False),
        ("home-light-390.png", "/", 390, 844, "light", False, False),
        ("home-light-390-full.png", "/", 390, 844, "light", True, False),
        ("home-light-320.png", "/", 320, 568, "light", False, False),
        ("home-dusk-390-full.png", "/", 390, 844, "dusk", True, False),
        ("home-confirm-390.png", "/", 390, 844, "light", False, True),
        ("vs-light-1440.png", "/vs/", 1440, 900, "light", True, False),
        ("vs-light-390.png", "/vs/", 390, 844, "light", True, False),
        ("trust-light-1440.png", "/trust/", 1440, 900, "light", True, False),
    ]

    for filename, route, vw, vh, theme, full_page, open_confirm in shots:
        context = browser.new_context(
            viewport={"width": vw, "height": vh},
            device_scale_factor=2,
        )
        page = context.new_page()
        try:
            page.goto(f"{base_url}{route}", wait_until="load", timeout=20000)
            wait_for_page_ready(page)

            if theme == "dusk":
                switch_theme_to_dusk(page)
            else:
                page.wait_for_timeout(200)

            if open_confirm:
                trigger = page.locator("#btn-trigger-confirm").first
                if trigger.count() > 0:
                    trigger.scroll_into_view_if_needed()
                    trigger.click()
                    page.wait_for_timeout(250)

            target = out_dir / filename
            page.screenshot(path=str(target), full_page=full_page)
            report.screenshots_saved.append(str(target))
        finally:
            context.close()


# ---------------------------------------------------------------------------
# 6. Static Contract Checks (markup, CSP, assets, copy) + Live Preview Smoke
# ---------------------------------------------------------------------------

PAGE_FILES: Dict[str, str] = {
    "/": "index.html",
    "/trust/": "trust/index.html",
    "/benchmarks/": "benchmarks/index.html",
    "/vs/": "vs/index.html",
}


class _MarkupAudit(HTMLParser):
    """Collects ids, id references, images without alt, and unnamed controls."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.ids: List[str] = []
        self.refs: List[Tuple[str, str]] = []
        self.imgs_without_alt: List[str] = []
        self.h1_count = 0
        self.inline_scripts: List[str] = []
        self._script_buf: Optional[List[str]] = None
        self._button_stack: List[Dict[str, Any]] = []
        self.unnamed_controls: List[str] = []

    def handle_starttag(self, tag: str, attrs: List[Tuple[str, Optional[str]]]) -> None:
        a = {k: (v or "") for k, v in attrs}
        if "id" in a:
            self.ids.append(a["id"])
        for key in ("aria-controls", "aria-labelledby", "aria-describedby"):
            if key in a:
                for ref in a[key].split():
                    self.refs.append((key, ref))
        if tag == "img" and "alt" not in a:
            self.imgs_without_alt.append(a.get("src", "?"))
        if tag == "h1":
            self.h1_count += 1
        if tag == "script" and "src" not in a:
            self._script_buf = []
        if tag in ("button", "a") and "href" in a or tag == "button":
            self._button_stack.append({"tag": tag, "label": bool(a.get("aria-label") or a.get("aria-labelledby")), "text": "", "id": a.get("id", "")})

    def handle_endtag(self, tag: str) -> None:
        if tag == "script" and self._script_buf is not None:
            self.inline_scripts.append("".join(self._script_buf))
            self._script_buf = None
        if tag in ("button", "a") and self._button_stack and self._button_stack[-1]["tag"] == tag:
            item = self._button_stack.pop()
            if not item["label"] and not item["text"].strip():
                self.unnamed_controls.append(f"<{tag}{('#' + item['id']) if item['id'] else ''}>")

    def handle_data(self, data: str) -> None:
        if self._script_buf is not None:
            self._script_buf.append(data)
        elif self._button_stack:
            self._button_stack[-1]["text"] += data


def _csp_from_worker(worker_text: str) -> str:
    return "\n".join(re.findall(r'"((?:default|base|frame|form|img|style|font|script)-[^"]*)"', worker_text))


def run_static_contract_checks(site_dir: Path, report: ProbeReport) -> None:
    worker_path = site_dir.parent / "worker.mjs"
    worker_text = worker_path.read_text(encoding="utf-8") if worker_path.is_file() else ""
    csp = _csp_from_worker(worker_text)
    if not worker_text:
        report.fail("CSP", "website/worker.mjs", "worker.mjs is missing, so the production CSP cannot be verified")

    texts: Dict[str, str] = {}
    for route, rel in PAGE_FILES.items():
        path = site_dir / rel
        if not path.is_file():
            report.fail("STATIC", rel, "Page is missing")
            continue
        html = path.read_text(encoding="utf-8")
        texts[route] = html

        if not re.search(r'<html[^>]+lang="en"', html):
            report.fail("A11Y_STATIC", rel, "Missing <html lang=\"en\">")
        if '<main id="main">' not in html or 'class="skip-link"' not in html:
            report.fail("A11Y_STATIC", rel, "Missing <main id=\"main\"> or skip link")
        if re.search(r"<[^>]+\sstyle\s*=", html) or "<style" in html:
            report.fail("CSP", rel, "Inline style attribute or <style> block would be blocked by the production CSP")
        if re.search(r"<[^>]+\son[a-z]+\s*=", html):
            report.fail("CSP", rel, "Inline event-handler attribute would be blocked by the production CSP")
        if "api.fontshare.com/v2/css?f[]=cabinet-grotesk" not in html:
            report.fail("FONTS", rel, "Cabinet Grotesk is not loaded from the Fontshare CDN")
        for family in ("Inter:wght", "IBM+Plex+Mono", "Plus+Jakarta+Sans"):
            if family not in html:
                report.fail("FONTS", rel, f"Missing Google Fonts family {family}")

        audit = _MarkupAudit()
        audit.feed(html)
        if audit.h1_count != 1:
            report.fail("A11Y_STATIC", rel, f"Expected exactly one <h1>, found {audit.h1_count}")
        dupes = sorted({i for i in audit.ids if audit.ids.count(i) > 1})
        if dupes:
            report.fail("A11Y_STATIC", rel, f"Duplicate id(s): {dupes}")
        for key, ref in audit.refs:
            if ref not in audit.ids:
                report.fail("A11Y_STATIC", rel, f"{key} points to a missing id {ref!r}")
        if audit.imgs_without_alt:
            report.fail("A11Y_STATIC", rel, f"Images without alt text: {audit.imgs_without_alt}")
        if audit.unnamed_controls:
            report.fail("A11Y_STATIC", rel, f"Buttons or links without an accessible name: {audit.unnamed_controls}")

        for script in audit.inline_scripts:
            digest = base64.b64encode(hashlib.sha256(script.encode("utf-8")).digest()).decode("ascii")
            if f"'sha256-{digest}'" not in csp:
                report.fail("CSP", rel, f"Inline script hash sha256-{digest} is missing from worker.mjs script-src")

        for host in sorted(set(re.findall(r'(?:href|src)="https?://([^/"\s]+)', html))):
            if host not in ALLOWED_EXTERNAL_HOSTS:
                report.fail("EXTERNAL_HOST", rel, f"Unexpected external host {host!r}")
        for host in sorted(set(re.findall(r'<link[^>]+rel="stylesheet"[^>]+href="https://([^/"]+)', html))):
            if f"https://{host}" not in csp:
                report.fail("CSP", rel, f"Stylesheet host https://{host} is not allowed by worker.mjs style-src")

        if DMG_URL not in html:
            report.fail("DMG_CTA", rel, "Page does not link the direct .dmg download")
        if "Apple Silicon · macOS 14+ · v0.3.0 · Free &amp; MIT" not in html:
            report.fail("DMG_CTA", rel, "Page is missing the .dmg sublabel")
        if "Download<span class=\"dl-rest\"> for Mac (.dmg)</span>" not in html:
            report.fail("DMG_CTA", rel, "Page is missing the 'Download for Mac (.dmg)' button label")

    for host in ("https://api.fontshare.com", "https://cdn.fontshare.com"):
        if host not in csp:
            report.fail("CSP", "website/worker.mjs", f"CSP does not allow {host}")

    home = texts.get("/", "")
    if home:
        if home.count(DMG_URL) < 3:
            report.fail("DMG_CTA", "index.html", f"Expected the .dmg link in navbar, hero, and install, found {home.count(DMG_URL)}")
        if home.count("⌥Space") < 3:
            report.fail("COPY", "index.html", "Home page should feature ⌥Space prominently")
        if home.count(f'data-copy="{CLI_COMMAND}"') < 2:
            report.fail("CLI_TAB", "index.html", "Copyable terminal install command must appear beside the .dmg in hero and install")
        for asset in REQUIRED_ASSETS:
            if asset not in home:
                report.fail("ASSETS", "index.html", f"Native SwiftUI screenshot {asset} is not used")
            if not (site_dir / asset).is_file():
                report.fail("ASSETS", asset, "Screenshot file is missing")
        for fragment in ('id="workflow"', 'id="companion"', 'id="demo"', 'id="native"', 'id="features"', 'id="compare"', 'id="install"'):
            if fragment not in home:
                report.fail("STRUCTURE", "index.html", f"Missing section {fragment}")
        if "<ol" not in home or home.count('data-step="0') != 5:
            report.fail("WORKFLOW", "index.html", "Expected a numbered 01-05 workflow list")
        for brand in ("oxearth", "freefall", "openai"):
            if f'data-brand="{brand}"' not in home:
                report.fail("BRAND_MARK", "index.html", f"Missing inline {brand} brand mark")

    vs_html = texts.get("/vs/", "")
    if vs_html:
        for brand in ("oxearth", "freefall", "openai"):
            if f'data-brand="{brand}"' not in vs_html:
                report.fail("BRAND_MARK", "vs/index.html", f"Missing inline {brand} brand mark")

    css_path = site_dir / "styles.css"
    if css_path.is_file():
        css = css_path.read_text(encoding="utf-8")
        for needle in ("#FAF9F6", "#0B0C0E", "-0.035em", '"Cabinet Grotesk"', '"Plus Jakarta Sans"', "-apple-system", '"Inter"', '"IBM Plex Mono"'):
            if needle.lower() not in css.lower():
                report.fail("DESIGN_SYSTEM", "styles.css", f"Design token {needle} is missing")
    else:
        report.fail("STATIC", "styles.css", "Stylesheet is missing")

    llms = site_dir / "llms.txt"
    if llms.is_file():
        text = llms.read_text(encoding="utf-8")
        for needle in (DMG_URL, "⌥Space", "Right Option", "Hey Earth", "0.3.0"):
            if needle not in text:
                report.fail("LLMS_TXT", "llms.txt", f"llms.txt does not mention {needle!r}")

    install = site_dir / "install.sh"
    if install.is_file():
        body = install.read_text(encoding="utf-8")
        if 'OXEARTH_VERSION:-0.3.0' not in body:
            report.fail("INSTALL_SH", "install.sh", "Installer does not default to 0.3.0")
        syntax = subprocess.run(["sh", "-n", str(install)], capture_output=True, text=True)
        if syntax.returncode != 0:
            report.fail("INSTALL_SH", "install.sh", f"sh -n failed: {syntax.stderr.strip()}")


def check_live_preview(live_url: str, site_dir: Path, report: ProbeReport) -> str:
    """Confirm a running preview server serves exactly the bytes in website/public/.

    Returns a human status line. A server that is not running (or is not an
    OxEarth preview) is reported as skipped rather than failed."""
    base = live_url.rstrip("/")
    try:
        with urllib.request.urlopen(f"{base}/", timeout=4) as resp:
            home_bytes = resp.read()
            status = resp.status
    except (urllib.error.URLError, OSError, TimeoutError):
        return f"skipped ({base} is not reachable)"
    if status != 200 or b"OxEarth" not in home_bytes:
        return f"skipped ({base} is not serving an OxEarth page)"

    mismatches = 0
    checked = 0
    targets = [f"/{rel}" for rel in PAGE_FILES.values()] + ["/styles.css", "/app.js", "/llms.txt", "/install.sh"]
    targets += [f"/{asset}" for asset in REQUIRED_ASSETS]
    for target in targets:
        on_disk = site_dir / target.lstrip("/")
        url_path = "/" + target.lstrip("/").removesuffix("index.html")
        try:
            with urllib.request.urlopen(f"{base}{url_path}", timeout=6) as resp:
                served = resp.read()
                code = resp.status
        except (urllib.error.URLError, OSError, TimeoutError) as exc:
            report.fail("LIVE_PREVIEW", f"{base}{url_path}", f"Request failed: {exc}")
            continue
        checked += 1
        if code != 200:
            report.fail("LIVE_PREVIEW", f"{base}{url_path}", f"HTTP {code}")
        elif on_disk.is_file() and served != on_disk.read_bytes():
            mismatches += 1
            report.fail("LIVE_PREVIEW", f"{base}{url_path}", "Served bytes differ from website/public/ (stale preview?)")
    served_home = home_bytes.decode("utf-8", errors="replace")
    if DMG_URL not in served_home:
        report.fail("LIVE_PREVIEW", f"{base}/", "Live preview home page does not link the .dmg download")
    return f"{checked} files served byte-for-byte from {base}/" if not mismatches else f"{mismatches} stale file(s) at {base}/"


# ---------------------------------------------------------------------------
# CLI Entrypoint
# ---------------------------------------------------------------------------

def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    default_site = Path(__file__).resolve().parent.parent / "website" / "public"
    parser = argparse.ArgumentParser(
        description="Deterministic Playwright + Leak + Contrast + ARIA probe for OxEarth website."
    )
    parser.add_argument(
        "--site-dir",
        type=Path,
        default=default_site,
        help=f"Path to static site root (default: {default_site})",
    )
    parser.add_argument(
        "--screenshots-dir",
        type=Path,
        default=None,
        help="Optional directory to save Retina (2x) visual review PNGs.",
    )
    parser.add_argument(
        "--json-out",
        type=Path,
        default=None,
        help="Optional path to write machine-readable JSON probe report.",
    )
    parser.add_argument(
        "--live-url",
        default="http://127.0.0.1:8090",
        help="Running preview server to verify byte-for-byte against --site-dir "
        "(skipped when nothing is listening; use 'none' to disable).",
    )
    return parser.parse_args(argv)


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = parse_args(argv)
    site_dir = args.site_dir.resolve()
    if not site_dir.is_dir():
        print(f"ERROR: Site directory does not exist: {site_dir}", file=sys.stderr)
        return 1

    report = ProbeReport()

    # 1. Content Hash
    print("== [1/7] Deterministic Content Hash ==")
    sha, file_count, total_bytes = compute_site_hash(site_dir)
    report.build_sha256 = sha
    report.file_count = file_count
    report.total_bytes = total_bytes
    print(f"BUILD_SHA256: {sha}")
    print(f"Site root:    {site_dir} ({file_count} files, {total_bytes:,} bytes)")

    # 2. Leak & CSS Root Overflow Scan
    print("\n== [2/7] Hard Leak Blacklist & CSS Root Overflow Scan ==")
    before_leak = len(report.failures)
    run_leak_and_css_scan(site_dir, report)
    leak_fails = len(report.failures) - before_leak
    print(f"Static scan failures: {leak_fails}")

    # 3. Static contract: .dmg CTA, brand marks, screenshots, fonts, CSP hashes, ids, a11y basics
    print("\n== [3/7] Static Contract (.dmg CTA, brand marks, assets, fonts, CSP, ARIA) ==")
    before_contract = len(report.failures)
    run_static_contract_checks(site_dir, report)
    print(f"Static contract failures: {len(report.failures) - before_contract}")

    # Import Playwright after static checks so syntax/static tools stay lightweight.
    try:
        from playwright.sync_api import sync_playwright
    except ImportError:
        print(
            "ERROR: playwright is not installed in this Python interpreter. "
            "Run with the project virtualenv (e.g. .venv/bin/python scripts/probe_site.py).",
            file=sys.stderr,
        )
        return 1

    # 3, 4, 5. Live Chromium Checks + Screenshots
    server, _thread, base_url = start_static_server(site_dir)
    try:
        with sync_playwright() as p:
            browser, channel = launch_browser(p)
            report.browser_channel = channel
            try:
                print(f"\n== [4/7] {len(VIEWPORTS)}-Viewport x {len(ROUTES)}-Route x {len(THEMES)}-Theme Matrix ({channel}) ==")
                before_matrix = len(report.failures)
                run_matrix_checks(browser, base_url, report)
                matrix_fails = len(report.failures) - before_matrix
                print(
                    f"Matrix runs completed: {report.matrix_checks_run} "
                    f"(failures: {matrix_fails})"
                )

                print("\n== [5/7] Interactive UX, ARIA & Live-Resize Suite ==")
                before_ux = len(report.failures)
                run_interactive_suite(browser, base_url, report)
                ux_fails = len(report.failures) - before_ux
                print(
                    f"Interactive checks completed: {report.interactive_checks_run} "
                    f"(failures: {ux_fails})"
                )

                print("\n== [6/7] Live Preview Server Smoke Check ==")
                if str(args.live_url).lower() == "none":
                    print("Live preview check: disabled (--live-url none)")
                else:
                    before_live = len(report.failures)
                    live_status = check_live_preview(str(args.live_url), site_dir, report)
                    print(f"Live preview check: {live_status} (failures: {len(report.failures) - before_live})")

                if args.screenshots_dir is not None:
                    print(f"\n== [7/7] Exporting Retina Visual Review PNGs -> {args.screenshots_dir} ==")
                    export_screenshots(browser, base_url, args.screenshots_dir, report)
                    for shot in report.screenshots_saved:
                        size_kb = Path(shot).stat().st_size / 1024.0
                        print(f"  saved: {shot} ({size_kb:.1f} KiB)")
                else:
                    print("\n== [7/7] Visual Review Screenshots (skipped; pass --screenshots-dir) ==")
            finally:
                browser.close()
    finally:
        server.shutdown()
        server.server_close()

    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "build_sha256": report.build_sha256,
            "file_count": report.file_count,
            "total_bytes": report.total_bytes,
            "browser_channel": report.browser_channel,
            "matrix_checks_run": report.matrix_checks_run,
            "interactive_checks_run": report.interactive_checks_run,
            "screenshots_saved": report.screenshots_saved,
            "failure_count": len(report.failures),
            "failures": [
                {"category": f.category, "location": f.location, "detail": f.detail}
                for f in report.failures
            ],
        }
        args.json_out.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    # Final Summary
    print("\n" + "=" * 72)
    print(f"PROBE VERDICT: {'PASS (0 failures)' if not report.failures else f'FAIL ({len(report.failures)} failures)'}")
    print(f"BUILD_SHA256:  {report.build_sha256}")
    print("=" * 72)

    if report.failures:
        by_cat: Dict[str, int] = {}
        for f in report.failures:
            by_cat[f.category] = by_cat.get(f.category, 0) + 1
        print("Failure breakdown by category:")
        for cat, count in sorted(by_cat.items()):
            print(f"  - {cat}: {count}")
        print("\nItemized failures:")
        for idx, f in enumerate(report.failures, start=1):
            print(f"  {idx:3d}. [{f.category}] {f.location} — {f.detail}")
        return 1

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
