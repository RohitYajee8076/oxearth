#!/usr/bin/env python3
"""Release artifact allowlist validator — prevents unexpected files or bad SHA256SUMS from reaching a release."""
from __future__ import annotations

import hashlib
from pathlib import Path
import re
import sys

ALLOWED_PATTERNS = [
    re.compile(r"^oxearth-\d+\.\d+\.\d+-py3-none-any\.whl$"),
    re.compile(r"^oxearth-\d+\.\d+\.\d+\.tar\.gz$"),
    re.compile(r"^OxEarth-\d+\.\d+\.\d+-arm64\.dmg$"),
    re.compile(r"^oxearth-sbom\.spdx\.json$"),
    re.compile(r"^SHA256SUMS$"),
]


def verify_dist_dir(dist_dir: Path) -> None:
    if not dist_dir.is_dir():
        raise SystemExit(f"Not a directory: {dist_dir}")

    files = sorted(p for p in dist_dir.iterdir())
    for p in files:
        if p.is_dir() or p.is_symlink():
            raise SystemExit(f"Disallowed directory or symlink in release dist: {p.name}")
        if not any(rx.match(p.name) for rx in ALLOWED_PATTERNS):
            raise SystemExit(f"Unexpected file in release dist (not allowlisted): {p.name}")

    sums_path = dist_dir / "SHA256SUMS"
    if not sums_path.is_file():
        raise SystemExit("Missing SHA256SUMS in release dist")

    recorded = {}
    for line in sums_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) != 2:
            raise SystemExit(f"Malformed SHA256SUMS line: {line!r}")
        digest, fname = parts[0].lower(), parts[1].lstrip("*")
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise SystemExit(f"Invalid SHA-256 hex digest for {fname}")
        recorded[fname] = digest

    expected_names = {p.name for p in files if p.name != "SHA256SUMS"}
    if set(recorded.keys()) != expected_names:
        raise SystemExit(f"SHA256SUMS entries {sorted(recorded)} != dist files {sorted(expected_names)}")

    for fname, expected_hex in recorded.items():
        actual_hex = hashlib.sha256((dist_dir / fname).read_bytes()).hexdigest()
        if actual_hex != expected_hex:
            raise SystemExit(f"Checksum mismatch for {fname}: expected {expected_hex}, got {actual_hex}")

    print(f"Verified {len(recorded)} release artifacts and SHA256SUMS cleanly.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: release_files.py <dist_dir>")
    verify_dist_dir(Path(sys.argv[1]))
