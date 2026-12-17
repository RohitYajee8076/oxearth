from __future__ import annotations

import ipaddress
import json
import os
import re
import secrets
import socket
import stat
from pathlib import Path
from typing import Iterable, Literal, Mapping, Optional
from urllib.parse import urlsplit, urlunsplit


ProviderRole = Literal["planner", "decider", "stt"]
_DISCLOSURES = {
    "planner": ("Planner", "task text and any screenshots or accessibility data supplied to it"),
    "decider": ("Safety decider", "proposed actions and any task or screen context supplied to it"),
    "stt": ("Speech transcription", "microphone audio supplied for transcription"),
}
_LABEL = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z", re.ASCII)
_NUMERIC_SUFFIX = re.compile(r"(?:[0-9]+|0x[0-9a-f]*)\Z", re.ASCII)
_AUTHORITY = re.compile(r"(?:[a-zA-Z0-9.-]+|\[[0-9a-fA-F:.]+\])(?::[0-9]{1,5})?\Z", re.ASCII)
_MAX_POLICY_BYTES = 64 * 1024


class EgressPolicyError(PermissionError):
    """A provider endpoint or its local policy could not be verified."""


def _host(value: str) -> str:
    value = value.lower().removesuffix(".")
    if not value.isascii() or "%" in value:
        raise EgressPolicyError("Provider hosts must use ASCII DNS names or canonical IP literals.")
    try:
        return str(ipaddress.ip_address(value))
    except ValueError:
        labels = value.split(".")
        if (
            len(value) > 253
            or not all(_LABEL.fullmatch(label) for label in labels)
            or _NUMERIC_SUFFIX.fullmatch(labels[-1])
        ):
            raise EgressPolicyError("Invalid or ambiguous provider hostname.") from None
        return value


def _patterns(values: Iterable[str]) -> frozenset[str]:
    if isinstance(values, str):
        raise EgressPolicyError("An egress allowlist must be a collection of hostnames.")
    normalized = set()
    for value in values:
        if not isinstance(value, str):
            raise EgressPolicyError("An egress allowlist entry must be a hostname.")
        if value.startswith("*."):
            domain = _host(value[2:])
            if ":" in domain or "." not in domain or re.fullmatch(r"[0-9.]+", domain):
                raise EgressPolicyError("Egress wildcards must name a DNS domain.")
            normalized.add("*." + domain)
        else:
            normalized.add(_host(value))
    return frozenset(normalized)


def _literal_loopback(host: str) -> bool:
    ip = ipaddress.ip_address(host)
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return ip.is_loopback


def _loopback(host: str) -> bool:
    if host == "localhost":
        try:
            addresses = socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)
            return bool(addresses) and all(_literal_loopback(a[4][0]) for a in addresses)
        except (OSError, ValueError):
            return False
    try:
        return _literal_loopback(host)
    except ValueError:
        return False


class EgressPolicy:
    """Allow only loopback or explicitly approved HTTPS providers.

    Validate at the transport boundary; the transport must disable proxies for
    loopback and either disable redirects or validate each redirect separately.
    """

    def __init__(
        self,
        allowed_hosts: Iterable[str] = (),
        *,
        local_only: bool = False,
        role_hosts: Optional[Mapping[ProviderRole, Iterable[str]]] = None,
    ) -> None:
        if type(local_only) is not bool:
            raise EgressPolicyError("local_only must be a boolean.")
        self.local_only = local_only
        self.allowed_hosts = _patterns(allowed_hosts)
        self._role_hosts = {}
        for role, hosts in (role_hosts or {}).items():
            if role not in _DISCLOSURES:
                raise EgressPolicyError("Unknown provider role in egress policy.")
            self._role_hosts[role] = _patterns(hosts)

    @staticmethod
    def default_path() -> Path:
        return Path.home() / ".oxearth" / "egress_policy.json"

    @classmethod
    def load(cls, path: Optional[Path] = None) -> EgressPolicy:
        path = (path or cls.default_path()).expanduser()
        if os.name == "nt":
            if not path.exists():
                return cls()
            if path.is_symlink() or not path.is_file():
                raise EgressPolicyError("Egress policy must be a regular file.")
            try:
                payload = path.read_bytes()
                if len(payload) > _MAX_POLICY_BYTES:
                    raise EgressPolicyError("Egress policy is too large.")
                config = json.loads(payload)
                if not isinstance(config, dict):
                    raise EgressPolicyError("Egress policy must be a JSON object.")
                return cls(**config)
            except (ValueError, TypeError, AttributeError, OSError) as exc:
                if isinstance(exc, EgressPolicyError):
                    raise
                raise EgressPolicyError("Invalid egress policy.") from exc
        try:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return cls()
        except OSError as exc:
            raise EgressPolicyError("Could not safely open the egress policy.") from exc
        try:
            with os.fdopen(fd, "rb") as policy_file:
                info = os.fstat(policy_file.fileno())
                if (
                    not stat.S_ISREG(info.st_mode)
                    or info.st_uid != os.getuid()
                    or info.st_nlink != 1
                    or stat.S_IMODE(info.st_mode) != 0o600
                ):
                    raise EgressPolicyError("Egress policy must be a user-owned 0600 file.")
                payload = policy_file.read(_MAX_POLICY_BYTES + 1)
            if len(payload) > _MAX_POLICY_BYTES:
                raise EgressPolicyError("Egress policy is too large.")
            config = json.loads(payload)
            if not isinstance(config, dict):
                raise EgressPolicyError("Egress policy must be a JSON object.")
            return cls(**config)
        except (ValueError, TypeError, AttributeError, OSError) as exc:
            if isinstance(exc, EgressPolicyError):
                raise
            raise EgressPolicyError("Invalid egress policy.") from exc

    def save(self, path: Optional[Path] = None) -> None:
        path = (path or self.default_path()).expanduser()
        payload = json.dumps(
            {
                "local_only": self.local_only,
                "allowed_hosts": sorted(self.allowed_hosts),
                "role_hosts": {role: sorted(hosts) for role, hosts in self._role_hosts.items()},
            },
            indent=2,
            sort_keys=True,
        ).encode() + b"\n"
        if len(payload) > _MAX_POLICY_BYTES:
            raise EgressPolicyError("Egress policy is too large.")
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        if os.name == "nt":
            if path.parent.is_symlink() or path.is_symlink():
                raise EgressPolicyError("Egress policy cannot use symlinks.")
            tmp = path.parent / f".{path.name}.{secrets.token_hex(12)}"
            try:
                tmp.write_bytes(payload)
                os.replace(tmp, path)
            finally:
                if tmp.exists():
                    try:
                        tmp.unlink()
                    except OSError:
                        pass
            return
        directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        staging = f".{path.name}.{secrets.token_hex(12)}"
        created = False
        try:
            info = os.fstat(directory)
            if info.st_uid != os.getuid() or info.st_mode & 0o022:
                raise EgressPolicyError("Egress policy directory must not allow other users to write.")
            fd = os.open(staging, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
            created = True
            with os.fdopen(fd, "wb") as file:
                os.fchmod(file.fileno(), 0o600)
                file.write(payload)
                file.flush()
                os.fsync(file.fileno())
            os.replace(staging, path.name, src_dir_fd=directory, dst_dir_fd=directory)
            created = False
        finally:
            try:
                if created:
                    os.unlink(staging, dir_fd=directory)
            finally:
                os.close(directory)

    def _authorize(self, url: str, role: ProviderRole) -> tuple[str, str, bool]:
        if role not in _DISCLOSURES:
            raise EgressPolicyError("Unknown provider role.")
        if not url or "\\" in url or any(ord(char) <= 32 or ord(char) == 127 for char in url):
            raise EgressPolicyError(f"Invalid {role} provider URL.")
        try:
            parsed = urlsplit(url)
            host = _host(parsed.hostname or "")
            port = parsed.port
            if (
                parsed.scheme not in ("http", "https")
                or not _AUTHORITY.fullmatch(parsed.netloc)
                or parsed.fragment
                or port == 0
                or (parsed.netloc.startswith("[") != (":" in host))
            ):
                raise ValueError
        except ValueError:
            raise EgressPolicyError(f"Invalid {role} provider URL.") from None

        loopback = _loopback(host)
        if not loopback:
            if self.local_only:
                raise EgressPolicyError(f"{role} provider blocked: policy permits loopback only.")
            patterns = self._role_hosts.get(role, self.allowed_hosts)
            if host not in patterns and not any(
                pattern.startswith("*.") and host.endswith(pattern[1:]) for pattern in patterns
            ):
                raise EgressPolicyError(f"{role} provider hostname {host!r} is not allowlisted.")
            if parsed.scheme != "https":
                raise EgressPolicyError(f"{role} provider must use HTTPS outside loopback.")
        authority = f"[{host}]" if ":" in host else host
        if port is not None:
            authority += f":{port}"
        normalized = urlunsplit((parsed.scheme, authority, parsed.path, parsed.query, ""))
        return normalized, authority, loopback

    def validate_provider_url(self, url: str, role: ProviderRole = "planner") -> str:
        """Return the validated URL to use for this request, or raise without exposing secrets."""
        return self._authorize(url, role)[0]

    def describe_disclosure(self, url: str, role: ProviderRole = "planner") -> str:
        _, authority, loopback = self._authorize(url, role)
        name, data = _DISCLOSURES[role]
        location = "on this Mac (loopback only)" if loopback else "outside this Mac (HTTPS)"
        return f"{name} shares {data} with {authority} {location}."
