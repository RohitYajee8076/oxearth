from __future__ import annotations

import csv
import hashlib
import hmac
import io
import os
from pathlib import Path
import platform
import re
import secrets
import stat
import subprocess
import tempfile
from typing import Optional


class RuntimeSecurityError(RuntimeError):
    """Raised when OS runtime root, ACL, file-handle, or ownership verification fails closed."""


_SAFE_FLOW_FILENAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,120}\.oxflow\.yaml$")


def generate_owner_token() -> str:
    return secrets.token_hex(32)


def compute_owner_proof(token: str, role: str, nonce: str) -> str:
    if not token or len(token) < 32:
        raise RuntimeSecurityError("Owner token missing or shorter than 32 characters (fail-closed).")
    if not nonce or len(nonce) < 16:
        raise RuntimeSecurityError("Challenge nonce missing or shorter than 16 characters.")
    msg = f"oxearth-v1:{role}:{nonce}".encode("utf-8")
    return hmac.new(token.encode("utf-8"), msg, hashlib.sha256).hexdigest()


def verify_owner_proof(token: str, role: str, nonce: str, proof: str) -> bool:
    try:
        expected = compute_owner_proof(token, role, nonce)
    except RuntimeSecurityError:
        return False
    return hmac.compare_digest(expected, proof or "")


def ensure_private_runtime_root(base_dir: Optional[Path] = None) -> Path:
    """Create and verify a user-private runtime directory (0700 on POSIX, protected DACL on Windows)."""
    root = (base_dir or (Path.home() / ".oxearth" / "runtime")).expanduser()
    if root.is_symlink():
        raise RuntimeSecurityError(f"Refusing symlink runtime root: {root}")

    root.parent.mkdir(parents=True, exist_ok=True)
    if not root.exists():
        root.mkdir(mode=0o700, exist_ok=True)

    sys_name = platform.system()
    if sys_name in ("Darwin", "Linux"):
        _verify_posix_private_dir(root)
        run_dir = Path(tempfile.mkdtemp(prefix="run-", dir=str(root)))
        _verify_posix_private_dir(run_dir)
        return run_dir

    if sys_name == "Windows":
        _apply_and_verify_windows_private_dacl(root)
        run_dir = Path(tempfile.mkdtemp(prefix="run-", dir=str(root)))
        _apply_and_verify_windows_private_dacl(run_dir)
        return run_dir

    raise RuntimeSecurityError(f"Unsupported OS for private runtime root: {sys_name}")


def _verify_posix_private_dir(path: Path) -> None:
    """Open directory with O_NOFOLLOW|O_DIRECTORY and verify/chmod on the opened fd (zero symlink TOCTOU)."""
    flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(str(path), flags)
    except OSError as exc:
        raise RuntimeSecurityError(f"Runtime path is not a safe directory: {path} ({exc})") from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISDIR(st.st_mode):
            raise RuntimeSecurityError(f"Runtime path is not a directory: {path}")
        if hasattr(os, "getuid") and st.st_uid != os.getuid():
            raise RuntimeSecurityError(f"Runtime directory not owned by current user: {path}")
        if stat.S_IMODE(st.st_mode) != 0o700:
            os.fchmod(fd, 0o700)
            st = os.fstat(fd)
            if stat.S_IMODE(st.st_mode) != 0o700:
                raise RuntimeSecurityError(f"Failed to enforce 0700 on {path}")
    finally:
        os.close(fd)


def _current_windows_sid() -> str:
    proc = subprocess.run(["whoami", "/user", "/fo", "csv", "/nh"], capture_output=True, text=True, timeout=10)
    if proc.returncode != 0 or not proc.stdout.strip():
        raise RuntimeSecurityError("Failed to resolve current Windows user SID via whoami.")
    rows = list(csv.reader(io.StringIO(proc.stdout.strip())))
    if not rows or len(rows[0]) < 2 or not rows[0][1].startswith("S-1-"):
        raise RuntimeSecurityError("Unexpected whoami /user output.")
    return rows[0][1].strip()


def _apply_and_verify_windows_private_dacl(path: Path) -> None:
    sid = _current_windows_sid()
    inherit = "(OI)(CI)" if path.is_dir() else ""
    proc = subprocess.run(
        ["icacls", str(path), "/inheritance:r", "/grant:r", f"*{sid}:{inherit}F", f"*S-1-5-18:{inherit}F"],
        capture_output=True,
        text=True,
        timeout=15,
    )
    if proc.returncode != 0:
        raise RuntimeSecurityError(f"Failed to apply Windows private DACL: {proc.stderr.strip()}")
    check = subprocess.run(["icacls", str(path)], capture_output=True, text=True, timeout=15)
    if check.returncode != 0:
        raise RuntimeSecurityError("Failed to inspect Windows DACL on readback.")
    forbidden_principals = ("everyone:", "builtin\\users:", "nt authority\\authenticated users:")
    lower = check.stdout.lower()
    if any(fp in lower for fp in forbidden_principals):
        raise RuntimeSecurityError("Windows private DACL readback still contains shared principal ACEs.")


def validate_flow_filename(filename: str) -> str:
    if not filename or "/" in filename or "\\" in filename or ".." in filename or ":" in filename:
        raise RuntimeSecurityError(f"Invalid flow filename: {filename!r}")
    if not _SAFE_FLOW_FILENAME_RE.match(filename):
        raise RuntimeSecurityError(
            f"Flow filename {filename!r} must match ^[A-Za-z0-9][A-Za-z0-9._-]*.oxflow.yaml$"
        )
    return filename


def safe_read_flow_in_dir(flows_dir: Path, filename: str) -> str:
    """Open a .oxflow.yaml file safely without symlink/traversal races or fd double-close."""
    validate_flow_filename(filename)
    base = flows_dir.resolve()
    if platform.system() in ("Darwin", "Linux") and hasattr(os, "O_NOFOLLOW"):
        dir_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | os.O_NOFOLLOW
        dir_fd = os.open(str(base), dir_flags)
        try:
            fd = os.open(filename, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dir_fd)
            try:
                st = os.fstat(fd)
                if not stat.S_ISREG(st.st_mode):
                    raise RuntimeSecurityError("Flow path is not a regular file.")
                fh = os.fdopen(fd, "r", encoding="utf-8")
                fd = -1  # ownership transferred cleanly to fh; never double-close
            except Exception:
                if fd >= 0:
                    os.close(fd)
                raise
            with fh:
                return fh.read()
        finally:
            os.close(dir_fd)

    candidate = base / filename
    if candidate.is_symlink() or not candidate.is_file():
        raise RuntimeSecurityError(f"Flow file missing or symlink refused: {filename}")
    return candidate.read_text(encoding="utf-8")


def safe_write_flow_in_dir(flows_dir: Path, filename: str, content: str) -> Path:
    """Atomically write a .oxflow.yaml inside flows_dir without following symlinks."""
    validate_flow_filename(filename)
    flows_dir.mkdir(parents=True, exist_ok=True)
    base = flows_dir.resolve()
    target = base / filename
    if target.is_symlink():
        raise RuntimeSecurityError(f"Refusing to overwrite symlink flow: {filename}")

    tmp_fd, tmp_name = tempfile.mkstemp(prefix=".oxflow-", suffix=".tmp", dir=str(base))
    try:
        fh = os.fdopen(tmp_fd, "w", encoding="utf-8")
        tmp_fd = -1
        with fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, str(target))
    except Exception:
        if tmp_fd >= 0:
            os.close(tmp_fd)
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    return target
