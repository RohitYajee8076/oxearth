#!/usr/bin/env python3
"""Stage, audit, and sign the standalone Python "brain" that ships inside OxEarth.app.

    bundle_brain.py version             print the version declared in pyproject.toml
    bundle_brain.py stage APP           install a relocatable arm64 CPython 3.12 + OxEarth into APP
    bundle_brain.py leaks APP           fail if any personal or build-machine path leaked into the brain
    bundle_brain.py sign APP            sign every Mach-O inside the brain, then APP itself
    bundle_brain.py smoke APP           run the bundled brain in isolation (works on a mounted read-only DMG)

The brain lives in APP/Contents/Resources/brain/:
    python/         relocatable CPython (python-build-standalone)
    site-packages/  OxEarth and its runtime dependencies

Runs on the stock macOS Python 3.9, so it only uses the standard library.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import plistlib
import re
import secrets
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from pathlib import Path
from typing import Dict, Iterable, Iterator, List, Optional, Tuple

REPO = Path(__file__).resolve().parents[1]
BUILD = REPO / "build"

PBS_RELEASE = "20261215"
PBS_PYTHON = "3.12.16"
PBS_ASSET = f"cpython-{PBS_PYTHON}+{PBS_RELEASE}-aarch64-apple-darwin-install_only_stripped.tar.gz"
PBS_URL = f"https://github.com/astral-sh/python-build-standalone/releases/download/{PBS_RELEASE}/{PBS_ASSET}"
PBS_SHA256 = "608715a9847420a9928bdf8d2fb8138b85fdd688880a5f957c25513160597255"

PY_MINOR = "3.12"
BRAIN_REL = Path("Contents/Resources/brain")
# co_filename recorded in every .pyc; the canonical install location instead of the build machine's path.
CANONICAL_BRAIN = "/Applications/OxEarth.app/Contents/Resources/brain"

STDLIB_PRUNE = (
    "test", "idlelib", "tkinter", "turtledemo", "ensurepip", "lib2to3", "pydoc_data", "venv",
    "config-3.12-darwin", "turtle.py", "EXTERNALLY-MANAGED",
)
DYNLOAD_PRUNE_PREFIXES = ("_tkinter", "_test", "_xxtestfuzz", "xxlimited", "_ctypes_test", "xxsubtype")
LIB_PRUNE_PREFIXES = ("tcl", "tk", "itcl", "thread", "libtcl", "libtk", "pkgconfig", "libpython")
TOP_PRUNE = ("include", "share", "BUILD", "man")

MH_EXECUTE, MH_DYLIB, MH_BUNDLE = 2, 6, 8
BRAIN_ENTITLEMENTS = {
    "com.apple.security.cs.allow-jit": True,
    "com.apple.security.cs.allow-unsigned-executable-memory": True,
    "com.apple.security.cs.disable-library-validation": True,
}
SYSTEM_SHEBANG_PREFIXES = ("/usr/bin/", "/bin/", "/usr/sbin/", "/sbin/")
USERS_PATH = re.compile(rb"(?<![A-Za-z]:)/Users/[A-Za-z0-9._-]+")
# Documentation placeholders shipped by upstream packages, not paths from this machine.
USERS_PLACEHOLDERS = {b"username", b"user", b"name", b"me", b"you", b"foo", b"bar", b"example", b"Shared", b"Guest"}


class BrainError(Exception):
    pass


def log(message: str) -> None:
    print(f"bundle_brain: {message}", flush=True)


def run(cmd: List[str], *, env: Optional[Dict[str, str]] = None, cwd: Optional[Path] = None,
        capture: bool = False) -> "subprocess.CompletedProcess[str]":
    pipe = subprocess.PIPE if capture else None
    proc = subprocess.run(cmd, env=env, cwd=cwd, text=True, stdout=pipe, stderr=pipe)
    if proc.returncode != 0:
        detail = f"\n{proc.stdout}{proc.stderr}" if capture else ""
        raise BrainError(f"command failed ({proc.returncode}): {' '.join(cmd)}{detail}")
    return proc


# --------------------------------------------------------------------------- project metadata

def project_metadata() -> Tuple[str, List[str]]:
    text = (REPO / "pyproject.toml").read_text(encoding="utf-8")
    try:
        import tomllib  # type: ignore[import-not-found]
    except ModuleNotFoundError:
        section = re.search(r"^\[project\]\s*$(.*?)(?=^\[)", text, re.S | re.M)
        body = section.group(1) if section else ""
        version = re.search(r'^version\s*=\s*"([^"]+)"', body, re.M)
        deps = re.search(r"^dependencies\s*=\s*\[(.*?)\]", body, re.S | re.M)
        if not version:
            raise BrainError("pyproject.toml has no [project] version")
        return version.group(1), re.findall(r'"([^"]+)"', deps.group(1)) if deps else []
    project = tomllib.loads(text)["project"]
    return str(project["version"]), [str(d) for d in project.get("dependencies", [])]


def requirement_name(requirement: str) -> str:
    return re.split(r"[\s<>=!~;\[(]", requirement.strip(), maxsplit=1)[0]


def normalize_name(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


# --------------------------------------------------------------------------- file helpers

def walk_files(root: Path) -> Iterator[Path]:
    for dirpath, _dirs, files in os.walk(root):
        for name in files:
            yield Path(dirpath) / name


def is_real_file(path: Path) -> bool:
    return not path.is_symlink() and path.is_file()


def macho_kind(path: Path) -> Optional[str]:
    """Returns 'exec' or 'lib' for a Mach-O file, None for anything else."""
    try:
        with path.open("rb") as handle:
            head = handle.read(16)
            if len(head) < 16:
                return None
            if head[:4] in (b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
                # Fat file: inspect the first slice (Java class files share this magic, hence the count check).
                count = struct.unpack(">I", head[4:8])[0]
                if not 1 <= count <= 8:
                    return None
                handle.seek(8)
                entry = handle.read(24)
                offset = struct.unpack(">Q", entry[8:16])[0] if head[:4] == b"\xca\xfe\xba\xbf" \
                    else struct.unpack(">I", entry[8:12])[0]
                handle.seek(offset)
                head = handle.read(16)
            if head[:4] not in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe") or len(head) < 16:
                return None
            filetype = struct.unpack("<I", head[12:16])[0]
    except (OSError, struct.error):
        return None
    if filetype == MH_EXECUTE:
        return "exec"
    if filetype in (MH_DYLIB, MH_BUNDLE):
        return "lib"
    return None


def macho_files(root: Path) -> List[Tuple[Path, str]]:
    found = []
    for path in walk_files(root):
        if is_real_file(path):
            kind = macho_kind(path)
            if kind:
                found.append((path, kind))
    return sorted(found)


def lipo_archs(path: Path) -> List[str]:
    return run(["lipo", "-archs", str(path)], capture=True).stdout.split()


def clean_env(extra: Optional[Dict[str, str]] = None) -> Dict[str, str]:
    drop = ("PYTHON", "VIRTUAL_ENV", "__PYVENV", "PIP_TARGET", "PIP_USER", "PIP_PREFIX", "PIP_REQUIRE_VIRTUALENV")
    env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
    env.update(extra or {})
    return env


def app_brain(app: str) -> Tuple[Path, Path]:
    app_path = Path(app).resolve()
    if not (app_path / "Contents").is_dir():
        raise BrainError(f"not an app bundle: {app}")
    return app_path, app_path / BRAIN_REL


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


# --------------------------------------------------------------------------- python runtime source

def local_uv_python() -> Optional[Path]:
    root = Path(os.environ.get("UV_PYTHON_INSTALL_DIR") or Path.home() / ".local/share/uv/python")
    best: Optional[Tuple[Tuple[int, ...], Path]] = None
    seen = set()
    for candidate in sorted(root.glob(f"cpython-{PY_MINOR}*")):
        real = candidate.resolve()
        if real in seen:
            continue
        seen.add(real)
        exe = real / "bin" / f"python{PY_MINOR}"
        match = re.match(r"cpython-(\d+)\.(\d+)\.(\d+)", real.name)
        if not match or not exe.is_file() or not os.access(exe, os.X_OK):
            continue
        try:
            if lipo_archs(exe) != ["arm64"] or not (real / "lib" / f"libpython{PY_MINOR}.dylib").is_file():
                continue
        except BrainError:
            continue
        key = tuple(int(part) for part in match.groups())
        if best is None or key > best[0]:
            best = (key, real)
    return best[1] if best else None


def validate_tar_member(member: tarfile.TarInfo, target_root: Path) -> None:
    """Reject path traversal, absolute paths, and symlink/hardlink escapes outside `target_root`."""
    name = Path(member.name)
    if name.is_absolute() or ".." in name.parts:
        raise BrainError(f"unsafe path in archive: {member.name}")
    dest = (target_root / name).resolve(strict=False)
    if not dest.is_relative_to(target_root):
        raise BrainError(f"archive member escapes target: {member.name}")
    if member.issym() or member.islnk():
        if os.path.isabs(member.linkname):
            raise BrainError(f"unsafe absolute link in archive: {member.name} -> {member.linkname}")
        link_base = dest.parent if member.issym() else target_root
        resolved_link = (link_base / member.linkname).resolve(strict=False)
        if not resolved_link.is_relative_to(target_root):
            raise BrainError(f"unsafe link escaping archive root: {member.name} -> {member.linkname}")


def download_pinned_python() -> Path:
    cache = BUILD / "brain-cache"
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / PBS_ASSET
    if not archive.is_file() or sha256_file(archive) != PBS_SHA256:
        log(f"downloading {PBS_ASSET}")
        partial = archive.with_suffix(".part")
        run(["curl", "--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--tlsv1.2",
             "--retry", "3", "--output", str(partial), PBS_URL])
        actual = sha256_file(partial)
        if actual != PBS_SHA256:
            partial.unlink()
            raise BrainError(f"sha256 mismatch for {PBS_ASSET}: expected {PBS_SHA256}, got {actual}")
        partial.replace(archive)
    target = cache / f"extract-{PBS_RELEASE}"
    if target.exists():
        shutil.rmtree(target)
    target.mkdir()
    target_root = target.resolve()
    with tarfile.open(archive, "r:gz") as tar:
        members = tar.getmembers()
        for member in members:
            validate_tar_member(member, target_root)
        tar.extractall(target_root, members=members, filter="data")
    return target / "python"


def locate_python_source() -> Tuple[Path, str]:
    override = os.environ.get("OXEARTH_BRAIN_PYTHON_SRC")
    if override:
        return Path(override).resolve(), "OXEARTH_BRAIN_PYTHON_SRC"
    if os.environ.get("OXEARTH_BRAIN_DOWNLOAD") != "1":
        local = local_uv_python()
        if local:
            return local, "local uv cache"
    return download_pinned_python(), "python-build-standalone download"


# --------------------------------------------------------------------------- stage

def prune_python(python_root: Path) -> None:
    def rm(path: Path) -> None:
        if path.is_symlink() or path.is_file():
            path.unlink()
        elif path.is_dir():
            shutil.rmtree(path)

    for name in TOP_PRUNE:
        rm(python_root / name)
    bin_dir = python_root / "bin"
    for entry in list(bin_dir.iterdir()):
        if entry.name not in (f"python{PY_MINOR}", "python3", "python"):
            rm(entry)
    lib = python_root / "lib"
    for entry in list(lib.iterdir()):
        if entry.name.startswith(LIB_PRUNE_PREFIXES):
            rm(entry)
    stdlib = lib / f"python{PY_MINOR}"
    for name in STDLIB_PRUNE:
        rm(stdlib / name)
    for entry in list((stdlib / "lib-dynload").iterdir()):
        if entry.name.startswith(DYNLOAD_PRUNE_PREFIXES):
            rm(entry)
    # pip, setuptools, wheel and friends are build tools, not runtime.
    for entry in list((stdlib / "site-packages").iterdir()):
        rm(entry)


def prune_site_packages(site_packages: Path) -> None:
    shutil.rmtree(site_packages / "include", ignore_errors=True)
    for package in site_packages.iterdir():
        if package.is_dir() and not package.name.endswith(".dist-info"):
            for name in ("tests", "test"):
                shutil.rmtree(package / name, ignore_errors=True)


def scrub_sysconfigdata(python_root: Path, source_roots: Iterable[Path]) -> None:
    canonical = f"{CANONICAL_BRAIN}/python"
    for data in (python_root / "lib" / f"python{PY_MINOR}").glob("_sysconfigdata_*.py"):
        text = data.read_text(encoding="utf-8")
        for root in sorted({str(r) for r in source_roots}, key=len, reverse=True):
            text = text.replace(root, canonical)
        data.write_text(text, encoding="utf-8")


def drop_direct_urls(site_packages: Path) -> None:
    """pip records the local wheel's file:// path in direct_url.json, which would leak the build location."""
    for dist_info in site_packages.glob("*.dist-info"):
        marker = dist_info / "direct_url.json"
        if not marker.exists():
            continue
        marker.unlink()
        record = dist_info / "RECORD"
        if record.exists():
            keep = [ln for ln in record.read_text(encoding="utf-8").splitlines()
                    if not ln.startswith(f"{dist_info.name}/direct_url.json,")]
            record.write_text("\n".join(keep) + "\n", encoding="utf-8")


def add_module_entrypoint(site_packages: Path) -> None:
    """The wheel ships only the `oxearth` console script; the app launches `python -m oxearth`."""
    main = site_packages / "oxearth" / "__main__.py"
    if main.exists():
        return
    body = '"""Entry point for ``python -m oxearth``."""\nfrom oxearth.cli import main\n\nraise SystemExit(main())\n'
    main.write_text(body, encoding="utf-8")
    digest = base64.urlsafe_b64encode(hashlib.sha256(body.encode()).digest()).rstrip(b"=").decode()
    for record in site_packages.glob("oxearth-*.dist-info/RECORD"):
        with record.open("a", encoding="utf-8") as handle:
            handle.write(f"oxearth/__main__.py,sha256={digest},{len(body.encode())}\n")


def write_site_hook(python_root: Path) -> None:
    """Puts brain/site-packages on sys.path even under `python -I`, which ignores PYTHONPATH."""
    site = python_root / "lib" / f"python{PY_MINOR}" / "site-packages"
    site.mkdir(parents=True, exist_ok=True)
    (site / "oxearth-brain.pth").write_text(
        "import sys; sys.dont_write_bytecode = True\n../../../../site-packages\n", encoding="utf-8")


def thin_to_arm64(brain: Path) -> int:
    count = 0
    for path, _kind in macho_files(brain):
        archs = lipo_archs(path)
        if "arm64" not in archs:
            raise BrainError(f"{path.relative_to(brain)} has no arm64 slice (archs: {' '.join(archs)})")
        if archs != ["arm64"]:
            thinned = path.with_name(path.name + ".thin")
            run(["lipo", str(path), "-thin", "arm64", "-output", str(thinned)])
            os.chmod(thinned, stat.S_IMODE(path.stat().st_mode))
            thinned.replace(path)
        count += 1
    return count


def compile_brain(brain: Path, python: Path) -> None:
    for cache in [p for p in brain.rglob("__pycache__") if p.is_dir()]:
        shutil.rmtree(cache)
    # unchecked-hash pycs never depend on source mtimes, and the stripped co_filename keeps build paths out.
    for tree in (brain / "python" / "lib" / f"python{PY_MINOR}", brain / "site-packages"):
        run([str(python), "-I", "-B", "-m", "compileall", "-q", "-f", "--invalidation-mode", "unchecked-hash",
             "-s", str(brain), "-p", CANONICAL_BRAIN, str(tree)],
            env=clean_env())


def normalize_permissions(brain: Path) -> None:
    run(["xattr", "-cr", str(brain)])
    for dirpath, dirs, files in os.walk(brain):
        os.chmod(dirpath, 0o755)
        for name in files:
            path = Path(dirpath) / name
            if path.is_symlink():
                continue
            mode = path.stat().st_mode
            os.chmod(path, 0o755 if mode & stat.S_IXUSR else 0o644)


def cmd_stage(app: str) -> None:
    if sys.platform != "darwin" or os.uname().machine != "arm64":
        raise BrainError("staging the arm64 brain requires an Apple Silicon Mac")
    app_path, brain = app_brain(app)
    version, declared = project_metadata()
    source, origin = locate_python_source()
    log(f"python runtime: {source} ({origin})" if origin != "python-build-standalone download" else f"python runtime: {PBS_ASSET} ({origin})")

    if brain.exists():
        shutil.rmtree(brain)
    python_root = brain / "python"
    site_packages = brain / "site-packages"
    shutil.copytree(source, python_root, symlinks=True)
    site_packages.mkdir()
    python = python_root / "bin" / f"python{PY_MINOR}"
    # A private runtime that pip must be allowed to install into.
    (python_root / "lib" / f"python{PY_MINOR}" / "EXTERNALLY-MANAGED").unlink(missing_ok=True)

    work = BUILD / f"brain-work-{os.getpid()}"
    shutil.rmtree(work, ignore_errors=True)
    (work / "tmp").mkdir(parents=True)
    try:
        env = clean_env({"TMPDIR": str(work / "tmp"), "PIP_DISABLE_PIP_VERSION_CHECK": "1", "PIP_NO_INPUT": "1"})
        src_copy = work / "oxearth-src"
        src_copy.mkdir()
        for name in ("pyproject.toml", "README.md", "LICENSE"):
            shutil.copy2(REPO / name, src_copy / name)
        shutil.copytree(REPO / "src", src_copy / "src",
                        ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "*.egg-info"))
        log("building the OxEarth wheel")
        run([str(python), "-I", "-m", "pip", "wheel", "--no-deps", "--wheel-dir", str(work / "wheels"),
             str(src_copy)], env=env)
        wheel = next((work / "wheels").glob("oxearth-*.whl"))
        log("installing OxEarth and its runtime dependencies")
        run([str(python), "-I", "-m", "pip", "install", "--only-binary=:all:", "--no-compile",
             "--target", str(site_packages), str(wheel)], env=env)
    finally:
        shutil.rmtree(work, ignore_errors=True)

    shutil.rmtree(site_packages / "bin", ignore_errors=True)
    drop_direct_urls(site_packages)
    add_module_entrypoint(site_packages)
    installed = {normalize_name(p.name.split("-")[0]) for p in site_packages.glob("*.dist-info")}
    missing = [r for r in declared if normalize_name(requirement_name(r)) not in installed]
    if missing:
        raise BrainError(f"declared dependencies were not installed: {', '.join(missing)}")
    if "pytest" in installed:
        raise BrainError("dev dependency pytest leaked into the brain")
    staged = next(site_packages.glob("oxearth-*.dist-info"), None)
    if staged is None or staged.name != f"oxearth-{version}.dist-info":
        raise BrainError(f"staged OxEarth does not match pyproject version {version}")

    prune_python(python_root)
    prune_site_packages(site_packages)
    write_site_hook(python_root)
    scrub_sysconfigdata(python_root, {source, Path(os.path.realpath(source))})
    archs = thin_to_arm64(brain)
    compile_brain(brain, python)
    normalize_permissions(brain)

    size = int(run(["du", "-sk", str(brain)], capture=True).stdout.split()[0]) // 1024
    log(f"staged brain: {size} MB, {archs} arm64 Mach-O files, oxearth {version} -> {brain.relative_to(app_path)}")


# --------------------------------------------------------------------------- leaks

def leak_needles(app_path: Path) -> List[bytes]:
    paths = {Path.home(), REPO}
    paths |= {Path(os.path.realpath(p)) for p in list(paths)}
    generic = {"/", "/Applications", "/Volumes", "/Users", str(Path.home() / "Applications"), str(Path.home().parent)}
    if str(app_path.parent) not in generic:
        paths.add(app_path.parent)
    source = local_uv_python()
    if source:
        paths |= {source, Path(os.path.realpath(source))}
    return sorted({str(p).encode() for p in paths if str(p) not in generic}, key=len, reverse=True)


def scan_text(rel: Path, data: bytes, needles: List[bytes]) -> List[str]:
    findings = []
    for number, line in enumerate(data.split(b"\n"), 1):
        hit = next((n for n in needles if n in line), None)
        if hit is None:
            match = next((m for m in USERS_PATH.finditer(line)
                          if m.group(0).split(b"/")[2] not in USERS_PLACEHOLDERS), None)
            hit = match.group(0) if match else None
        if hit is not None:
            snippet = line.decode("utf-8", "replace").strip()[:120]
            findings.append(f"{rel}:{number}: {hit.decode('utf-8', 'replace')!r} in {snippet!r}")
        if number == 1 and line.startswith(b"#!"):
            interpreter = line[2:].decode("utf-8", "replace").strip().split(" ")[0]
            if interpreter.startswith("/") and not interpreter.startswith(SYSTEM_SHEBANG_PREFIXES):
                findings.append(f"{rel}:1: non-relocatable shebang {interpreter!r}")
    return findings


def find_leaks(app_path: Path, brain: Path) -> List[str]:
    needles = leak_needles(app_path)
    findings: List[str] = []
    for dirpath, dirs, files in os.walk(brain):
        for name in dirs + files:
            path = Path(dirpath) / name
            if path.is_symlink():
                target = os.readlink(path)
                resolved = Path(os.path.realpath(path))
                inside = brain in resolved.parents or resolved == brain
                if os.path.isabs(target) or not inside:
                    findings.append(f"{path.relative_to(brain)}: symlink escapes the brain -> {target}")
        for name in files:
            path = Path(dirpath) / name
            if path.is_symlink():
                continue
            data = path.read_bytes()
            rel = path.relative_to(brain)
            if b"\0" in data[:8192]:
                hit = next((n for n in needles if n in data), None)
                if hit is not None:
                    findings.append(f"{rel}: binary contains {hit.decode('utf-8', 'replace')!r}")
            else:
                findings.extend(scan_text(rel, data, needles))
    return findings


def cmd_leaks(app: str) -> None:
    app_path, brain = app_brain(app)
    if not brain.is_dir():
        raise BrainError(f"no brain staged at {brain}")
    findings = find_leaks(app_path, brain)
    if findings:
        for line in findings[:50]:
            print(f"LEAK {line}", file=sys.stderr)
        extra = f" (+{len(findings) - 50} more)" if len(findings) > 50 else ""
        raise BrainError(f"{len(findings)} leaked path(s) inside the brain{extra}")
    log("PASS leaks: no personal, home, or build-root paths inside the brain")


# --------------------------------------------------------------------------- sign

def codesign(path: Path, identity: str, *extra: str) -> None:
    run(["codesign", "--force", "--options", "runtime", "--timestamp=none", *extra, "--sign", identity, str(path)],
        capture=True)


def cmd_sign(app: str, entitlements: Optional[str]) -> None:
    app_path, brain = app_brain(app)
    identity = os.environ.get("OXEARTH_DMG_SIGN_IDENTITY") or "-"
    files = macho_files(brain)
    BUILD.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=BUILD, prefix="brain-sign-") as scratch:
        brain_entitlements = Path(scratch) / "brain.entitlements"
        brain_entitlements.write_bytes(plistlib.dumps(BRAIN_ENTITLEMENTS))
        # Libraries first, then executables, then the app that seals them all.
        for path, kind in files:
            if kind == "lib":
                codesign(path, identity)
        for path, kind in files:
            if kind == "exec":
                codesign(path, identity, "--entitlements", str(brain_entitlements))
    extra = ["--entitlements", entitlements] if entitlements else []
    codesign(app_path, identity, *extra)
    log(f"signed {len(files)} Mach-O files in the brain, then {app_path.name} (identity: {identity})")


# --------------------------------------------------------------------------- smoke

PROBE = r"""
import json, sys
mods = {}
for name in ("oxearth", "oxearth.cli", "oxearth.server.ws_brain", "yaml", "httpx", "playwright", "websockets"):
    mods[name] = __import__(name, fromlist=["_"]).__file__
print(json.dumps({"flags": sys.flags.isolated, "prefix": sys.prefix, "path": sys.path, "mods": mods}))
"""


def brain_env(brain: Path, home: Path) -> Dict[str, str]:
    return {
        "HOME": str(home),
        "PATH": "/usr/bin:/bin",
        "PYTHONPATH": str(brain / "site-packages"),
        "PYTHONHOME": str(brain / "python"),
        "OXEARTH_OWNER_TOKEN": secrets.token_hex(32),
    }


def serve_handshake(python: Path, env: Dict[str, str], home: Path, timeout: float = 45.0) -> str:
    flows = home / ".oxearth" / "flows"
    cwd = home / ".oxearth"
    flows.mkdir(parents=True, mode=0o700)
    proc = subprocess.Popen([str(python), "-I", "-m", "oxearth", "serve", "--port", "0", "--flows-dir", str(flows),
                             "--exit-on-eof"], cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True)
    ready: List[str] = []

    def reader() -> None:
        assert proc.stdout is not None
        for line in proc.stdout:
            if line.startswith("OXEARTH_BRAIN_READY "):
                ready.append(line.split(" ", 1)[1].strip())
                return

    thread = threading.Thread(target=reader, daemon=True)
    thread.start()
    deadline = time.monotonic() + timeout
    while not ready and proc.poll() is None and time.monotonic() < deadline:
        time.sleep(0.1)
    try:
        if not ready:
            err = proc.stderr.read()[-600:] if proc.poll() is not None and proc.stderr else ""
            raise BrainError(f"brain did not become ready (exit {proc.poll()}): {err}")
        if not ready[0].startswith("ws://127.0.0.1:"):
            raise BrainError(f"brain announced an unexpected endpoint: {ready[0]}")
        assert proc.stdin is not None
        proc.stdin.close()
        try:
            code = proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            raise BrainError("brain did not exit after stdin closed")
        if code != 0:
            raise BrainError(f"brain exited with {code} after stdin closed")
        return ready[0]
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()


def cmd_smoke(app: str) -> None:
    app_path, brain = app_brain(app)
    python = brain / "python" / "bin" / "python3"
    BUILD.mkdir(exist_ok=True)
    home = Path(tempfile.mkdtemp(dir=BUILD, prefix="brain-smoke-"))
    try:
        env = brain_env(brain, home)
        probe = json.loads(run([str(python), "-I", "-c", PROBE], env=env, cwd=home, capture=True).stdout)
        real_brain = str(brain.resolve())
        outside = [f"{name}={origin}" for name, origin in probe["mods"].items()
                   if not str(Path(origin).resolve()).startswith(real_brain)]
        outside += [entry for entry in probe["path"] if entry and not str(Path(entry).resolve()).startswith(real_brain)]
        if not probe["flags"] or outside:
            raise BrainError(f"brain is not self-contained; outside the bundle: {outside}")
        files = macho_files(brain)
        for path, _kind in files:
            if lipo_archs(path) != ["arm64"]:
                raise BrainError(f"{path.relative_to(brain)} is not arm64-only")
            run(["codesign", "--verify", "--strict", str(path)], capture=True)
        endpoint = serve_handshake(python, env, home)
        log(f"PASS smoke: isolated brain imports only from the bundle; {len(files)} Mach-O files are arm64 and "
            f"signed; `serve` announced {endpoint.rsplit(':', 1)[0]}:<port>")
    finally:
        shutil.rmtree(home, ignore_errors=True)


# --------------------------------------------------------------------------- main

def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("version", help="print the pyproject.toml version")
    for name in ("stage", "leaks", "sign", "smoke"):
        sp = sub.add_parser(name)
        sp.add_argument("app", help="path to OxEarth.app")
        if name == "sign":
            sp.add_argument("--entitlements", help="entitlements plist for the app itself")
    args = parser.parse_args(argv)
    try:
        if args.cmd == "version":
            print(project_metadata()[0])
        elif args.cmd == "stage":
            cmd_stage(args.app)
        elif args.cmd == "leaks":
            cmd_leaks(args.app)
        elif args.cmd == "sign":
            cmd_sign(args.app, args.entitlements)
        elif args.cmd == "smoke":
            cmd_smoke(args.app)
    except BrainError as exc:
        print(f"bundle_brain: ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
