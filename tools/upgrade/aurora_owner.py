#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Read-only machine-owner discovery and username-only ESP job staging.

Discovers the Mac's machine-owner accounts for an Aurora stub volume group
strictly read-only via `apfuse` (aurora-silicon/apfs), without mounting APFS
partitions or touching secrets:

  1. Checks the volume group's LocalPolicy directory in iSCPreboot.
  2. Reads non-secret owner records (UUIDs and short names only) from the
     stub volume group's unencrypted Preboot volume
     (`/<vgid>/var/db/{AdminUserRecoveryInfo,CryptoUserInfo,AllUsersInfo}.plist`).
  3. Cross-checks owner UUIDs and short names against the macOS volume group's
     unencrypted Preboot volume (works identically whether FileVault is on or
     off) and, when a macOS Data volume is unencrypted, its Open Directory
     records (`/private/var/db/dslocal/nodes/Default/users/*.plist`, reading
     only `name`, `generateduid`, and `realname`).
  4. Stages ONLY the verified owner username (never any password or secret)
     with the Stage 1 job JSON on the ESP for Recovery (1TR).

HARD BOUNDARY: this module never collects, accepts, reads, stores, or
transmits macOS passwords or authentication secrets.
"""
from __future__ import annotations

import argparse
from contextlib import contextmanager, suppress
from dataclasses import dataclass
import errno
import fcntl
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import stat
import subprocess
import sys

ISC_TYPE = "69646961-6700-11aa-aa11-00306543ecac"
APFS_TYPE = "7c3457ef-0000-11aa-aa11-00306543ecac"
CHOSEN = "/proc/device-tree/chosen/"
MAX_PLIST_BYTES = 1 << 20
MAX_DSLOCAL_FILES = 128

UUID_RE = re.compile(
    r"^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$"
)
NIL_UUID = "00000000-0000-0000-0000-000000000000"
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
# Safe macOS account short name: starts with ASCII alnum (never '-', '.', or '_'
# system accounts such as _mbsetupuser), contains no whitespace, control chars,
# NUL, slash, or shell metacharacters.
SAFE_USERNAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
RESERVED_USERNAMES = frozenset({"root", "daemon", "nobody"})
SAFE_OBJECT_NAME_RE = re.compile(r"^[A-Za-z0-9._/-]{1,255}$")
SAFE_BPUTIL_FLAGS_RE = re.compile(r"^-[a-zA-Z]{1,8}$")

JOB_SCHEMA_VERSION = 1
ALLOWED_JOB_KEYS = frozenset({
    "schema_version",
    "volume_group_uuid",
    "volume_name",
    "owner_username",
    "owner_uuid",
    "stage1_object",
    "stage1_sha256",
    "staged_at",
    "bputil_flags",
    "compress",
})
FORBIDDEN_KEY_SUBSTRINGS = (
    "pass",
    "secret",
    "cred",
    "token",
    "shadow",
    "kerberos",
    "auth",
    "keybag",
)


class OwnerError(Exception):
    """Raised when owner discovery, verification, or ESP job staging fails."""


@dataclass(frozen=True)
class ApfsVolume:
    slot: int
    name: str
    role: str
    uuid: str | None
    group: str | None
    encrypted: bool | None
    sealed: bool | None


@dataclass(frozen=True)
class OwnerAccount:
    username: str
    uuid: str
    real_name: str | None = None
    sources: tuple[str, ...] = ()

    def to_dict(self) -> dict:
        out = {
            "username": self.username,
            "uuid": self.uuid,
            "sources": list(self.sources),
        }
        if self.real_name:
            out["real_name"] = self.real_name
        return out


@dataclass(frozen=True)
class OwnerDiscoveryResult:
    volume_group: str
    stub_device: str
    isc_device: str | None
    local_policy_present: bool
    local_policy_retired: bool
    macos_devices: tuple[str, ...]
    encrypted_data_volume: bool | None
    owners: tuple[OwnerAccount, ...]

    def to_dict(self) -> dict:
        return {
            "volume_group": self.volume_group,
            "stub_device": self.stub_device,
            "isc_device": self.isc_device,
            "local_policy_present": self.local_policy_present,
            "local_policy_retired": self.local_policy_retired,
            "macos_devices": list(self.macos_devices),
            "encrypted_data_volume": self.encrypted_data_volume,
            "owners": [o.to_dict() for o in self.owners],
        }


def normalize_uuid(raw: object) -> str | None:
    if not isinstance(raw, str):
        return None
    val = raw.strip().upper()
    if UUID_RE.fullmatch(val) and val != NIL_UUID:
        return val
    return None


def validate_username(raw: object) -> str:
    if not isinstance(raw, str):
        raise OwnerError("owner username must be a string")
    if "\x00" in raw or "\r" in raw or "\n" in raw:
        raise OwnerError("owner username contains control characters")
    if not SAFE_USERNAME_RE.fullmatch(raw) or raw.lower() in RESERVED_USERNAMES:
        raise OwnerError(f"invalid or reserved owner username: {raw!r}")
    return raw


def _is_valid_username(raw: object) -> bool:
    try:
        validate_username(raw)
        return True
    except OwnerError:
        return False


def _clean_display_name(raw: object) -> str | None:
    if isinstance(raw, list) and raw:
        raw = raw[0]
    if not isinstance(raw, str):
        return None
    cleaned = " ".join(raw.replace("\x00", "").split()).strip()
    if not cleaned or len(cleaned) > 128:
        return None
    return cleaned


def _default_run(cmd: list[str]) -> tuple[int, bytes, bytes]:
    p = subprocess.run(cmd, capture_output=True, timeout=60)
    return p.returncode, p.stdout, p.stderr


def parse_apfuse_info(text: str) -> list[ApfsVolume]:
    """Parse `apfuse info <dev>` stdout into volume records."""
    volumes: list[ApfsVolume] = []
    cur: dict | None = None

    def flush():
        if cur is not None:
            volumes.append(ApfsVolume(
                slot=cur["slot"],
                name=cur["name"],
                role=cur["role"],
                uuid=cur["uuid"],
                group=cur["group"],
                encrypted=cur["encrypted"],
                sealed=cur["sealed"],
            ))

    for line in text.splitlines():
        m = re.match(r"^volume slot (\d+):\s*(.*)$", line)
        if m:
            flush()
            cur = {
                "slot": int(m.group(1)),
                "name": m.group(2).strip(),
                "role": "",
                "uuid": None,
                "group": None,
                "encrypted": None,
                "sealed": None,
            }
            continue
        if cur is None:
            continue
        s = line.strip()
        if s.startswith("role"):
            parts = s.split(None, 1)
            if len(parts) == 2:
                cur["role"] = parts[1].strip().lower()
        elif s.startswith("group uuid"):
            parts = s.split(None, 2)
            if len(parts) == 3:
                cur["group"] = normalize_uuid(parts[2])
        elif s.startswith("uuid"):
            parts = s.split(None, 1)
            if len(parts) == 2:
                cur["uuid"] = normalize_uuid(parts[1])
        elif s.startswith("encrypted"):
            parts = s.split(None, 1)
            if len(parts) == 2:
                val = parts[1].strip().lower()
                if val in ("true", "false"):
                    cur["encrypted"] = val == "true"
        elif s.startswith("sealed"):
            parts = s.split(None, 1)
            if len(parts) == 2:
                val = parts[1].strip().lower()
                if val in ("true", "false"):
                    cur["sealed"] = val == "true"
    flush()
    return volumes


def _apfuse_cat(dev: str, slot: int, path: str, apfuse: str, run) -> bytes | None:
    rc, stdout, _ = run([apfuse, "cat", f"--volume={slot}", path, dev])
    if rc != 0:
        return None
    if len(stdout) > MAX_PLIST_BYTES:
        raise OwnerError(f"{dev} slot {slot} {path} exceeds {MAX_PLIST_BYTES} bytes")
    return stdout


def _load_plist_dict(data: bytes, label: str) -> dict:
    try:
        obj = plistlib.loads(data)
    except Exception as e:
        raise OwnerError(f"malformed property list in {label}: {e}") from e
    if not isinstance(obj, dict):
        raise OwnerError(f"{label} is not a property list dictionary")
    return obj


def check_isc_local_policy(
    isc_dev: str,
    vgid: str,
    *,
    apfuse: str = "apfuse",
    run=_default_run,
) -> tuple[bool, bool]:
    """Return (active_local_policy_present, retired_local_policy_present).

    Reads only iSCPreboot's preboot volume directory tree (never xART, Hardware,
    or keybags).
    """
    vgid_norm = normalize_uuid(vgid)
    if not vgid_norm:
        raise OwnerError(f"invalid volume group UUID: {vgid!r}")
    rc, stdout, stderr = run([apfuse, "info", isc_dev])
    if rc != 0:
        raise OwnerError(
            f"could not inspect iSCPreboot {isc_dev}: {stderr.decode(errors='replace').strip()}"
        )
    vols = parse_apfuse_info(stdout.decode(errors="replace"))
    preboot = [v for v in vols if v.role.startswith("preboot")]
    if not preboot:
        raise OwnerError(f"{isc_dev} has no iSCPreboot preboot volume")
    slot = preboot[0].slot
    rc, walk_out, stderr = run([
        apfuse, "walk", "--no-content", "--no-xattrs", f"--volume={slot}", isc_dev,
    ])
    if rc != 0:
        raise OwnerError(
            f"could not walk iSCPreboot {isc_dev}: {stderr.decode(errors='replace').strip()}"
        )
    active_prefix = f"/{vgid_norm}/LocalPolicy/"
    retired_prefix = f"/{vgid_norm}/LocalPolicy.before-upgrade/"
    active = False
    retired = False
    for line in walk_out.decode(errors="replace").splitlines():
        for token in line.split():
            path = token if token.startswith("/") else f"/{token}"
            upper_path = path
            if upper_path.upper().startswith(active_prefix.upper()) and path.lower().endswith(".img4"):
                active = True
            elif upper_path.upper().startswith(retired_prefix.upper()) and path.lower().endswith(".img4"):
                retired = True
    return active, retired


def parse_crypto_user_info(data: bytes, label: str = "CryptoUserInfo.plist") -> dict[str, dict]:
    """Extract non-secret owner UUIDs from CryptoUserInfo.plist.

    Keys are owner UUIDs. Explicitly ignores PictureData, AuthenticationAuthority,
    and any secret blobs. Entries with explicit VolumeOwner=False are excluded.
    """
    pl = _load_plist_dict(data, label)
    owners: dict[str, dict] = {}
    for raw_key, entry in pl.items():
        uid = normalize_uuid(raw_key)
        if not uid or not isinstance(entry, dict):
            continue
        if entry.get("VolumeOwner") is False:
            continue
        short = entry.get("ShortName")
        if short is not None and not _is_valid_username(short):
            raise OwnerError(f"{label} contains invalid ShortName for {uid[:8]}…")
        owners[uid] = {
            "username": short if isinstance(short, str) else None,
            "real_name": _clean_display_name(entry.get("FullName") or entry.get("RealName")),
        }
    return owners


def parse_named_user_plist(data: bytes, label: str) -> dict[str, dict]:
    """Extract non-secret (short_name -> {uuid, real_name}) from AdminUserRecoveryInfo
    or AllUsersInfo plists. Never reads AuthenticationAuthority or picture data.
    """
    pl = _load_plist_dict(data, label)
    users: dict[str, dict] = {}
    for raw_name, entry in pl.items():
        if not isinstance(entry, dict):
            continue
        uid = normalize_uuid(entry.get("GeneratedUID"))
        if not uid:
            continue
        # Ignore Apple's internal setup/system accounts (e.g. _mbsetupuser) in AllUsersInfo;
        # in AdminUserRecoveryInfo any malformed/unsafe username is rejected explicitly by caller.
        users[str(raw_name)] = {
            "uuid": uid,
            "real_name": _clean_display_name(entry.get("RealName") or entry.get("FullName")),
        }
    return users


def read_preboot_owner_records(
    dev: str,
    preboot_slot: int,
    vgid: str,
    *,
    apfuse: str = "apfuse",
    run=_default_run,
) -> dict:
    """Read non-secret owner plists from `<dev>` Preboot `/<vgid>/var/db/`."""
    base = f"/{vgid}/var/db"
    admin_raw = _apfuse_cat(dev, preboot_slot, f"{base}/AdminUserRecoveryInfo.plist", apfuse, run)
    crypto_raw = _apfuse_cat(dev, preboot_slot, f"{base}/CryptoUserInfo.plist", apfuse, run)
    all_raw = _apfuse_cat(dev, preboot_slot, f"{base}/AllUsersInfo.plist", apfuse, run)

    admin_users = None
    if admin_raw is not None:
        raw_map = parse_named_user_plist(admin_raw, f"{dev}:{base}/AdminUserRecoveryInfo.plist")
        admin_users = {}
        for name, info in raw_map.items():
            # Every entry in AdminUserRecoveryInfo must carry a safe username.
            clean_name = validate_username(name)
            admin_users[clean_name] = info

    crypto_users = None
    if crypto_raw is not None:
        crypto_users = parse_crypto_user_info(crypto_raw, f"{dev}:{base}/CryptoUserInfo.plist")

    all_users_by_uuid: dict[str, dict] = {}
    if all_raw is not None:
        for name, info in parse_named_user_plist(all_raw, f"{dev}:{base}/AllUsersInfo.plist").items():
            if _is_valid_username(name):
                all_users_by_uuid[info["uuid"]] = {
                    "username": name,
                    "real_name": info["real_name"],
                }

    return {
        "admin": admin_users,
        "crypto": crypto_users,
        "all_by_uuid": all_users_by_uuid,
    }


def read_unencrypted_dslocal_users(
    dev: str,
    data_slot: int,
    *,
    apfuse: str = "apfuse",
    run=_default_run,
) -> dict[str, dict]:
    """Read UUID -> {username, real_name} from an UNENCRYPTED macOS Data volume's
    `/private/var/db/dslocal/nodes/Default/users/*.plist` read-only via `apfuse`.

    Strictly reads ONLY `name`, `generateduid`, and `realname`. Never touches
    `ShadowHashData`, `KerberosKeys`, or `authentication_authority`.
    """
    rc, walk_out, _ = run([
        apfuse, "walk", "--no-content", "--no-xattrs", f"--volume={data_slot}", dev,
    ])
    if rc != 0:
        return {}
    prefix = "/private/var/db/dslocal/nodes/Default/users/"
    user_paths: list[str] = []
    for line in walk_out.decode(errors="replace").splitlines():
        for token in line.split():
            path = token if token.startswith("/") else f"/{token}"
            if path.startswith(prefix) and path.endswith(".plist"):
                fname = path[len(prefix):]
                if "/" not in fname and not fname.startswith("_") and fname != "root.plist":
                    user_paths.append(path)
    by_uuid: dict[str, dict] = {}
    for path in sorted(set(user_paths))[:MAX_DSLOCAL_FILES]:
        raw = _apfuse_cat(dev, data_slot, path, apfuse, run)
        if raw is None:
            continue
        try:
            pl = _load_plist_dict(raw, f"{dev}:{path}")
        except OwnerError:
            continue
        names = pl.get("name")
        uids = pl.get("generateduid")
        if not (isinstance(names, list) and names and isinstance(uids, list) and uids):
            continue
        uid = normalize_uuid(uids[0])
        short = names[0]
        if not uid or not _is_valid_username(short):
            continue
        by_uuid[uid] = {
            "username": short,
            "real_name": _clean_display_name(pl.get("realname")),
        }
    return by_uuid


def _is_aurora_stub_container(
    dev: str,
    vols: list[ApfsVolume],
    *,
    apfuse: str,
    run,
) -> bool:
    """Exclude unsealed sibling stubs before scanning macOS Preboot and Data."""
    sys_vols = [v for v in vols if v.role.startswith("system")]
    if not sys_vols or any(v.sealed is True for v in sys_vols):
        return False
    # The APFS helper moves .IAPhysicalMedia to IAPhysicalMedia-disabled.plist
    # after enrollment. Keep the older spelling and app-only layouts too.
    markers = (
        "/.IAPhysicalMedia",
        "/IAPhysicalMedia-disabled.plist",
        "/.IAPhysicalMedia-disabled",
        "/Finish Installation.app/Contents/Info.plist",
        "/Aurora Installer.app/Contents/Info.plist",
        "/Omarchy Installer.app/Contents/Info.plist",
    )
    for v in sys_vols:
        for marker in markers:
            if _apfuse_cat(dev, v.slot, marker, apfuse, run) is not None:
                return True
    return False


def discover_volume_group_owners(
    stub_device: str,
    volume_group: str,
    *,
    isc_device: str | None = None,
    other_apfs_devices: list[str] | tuple[str, ...] = (),
    apfuse: str = "apfuse",
    run=_default_run,
    require_local_policy: bool = False,
) -> OwnerDiscoveryResult:
    """Discover and cross-verify real machine-owner accounts for `volume_group`.

    Read-only across `isc_device`, `stub_device`, and `other_apfs_devices`.
    """
    vgid = normalize_uuid(volume_group)
    if not vgid:
        raise OwnerError(f"invalid volume group UUID: {volume_group!r}")

    lp_active = False
    lp_retired = False
    if isc_device:
        lp_active, lp_retired = check_isc_local_policy(isc_device, vgid, apfuse=apfuse, run=run)
        if require_local_policy and not (lp_active or lp_retired):
            raise OwnerError(
                f"no LocalPolicy found for volume group {vgid} in iSCPreboot {isc_device}"
            )

    rc, stdout, stderr = run([apfuse, "info", stub_device])
    if rc != 0:
        raise OwnerError(
            f"could not inspect stub container {stub_device}: {stderr.decode(errors='replace').strip()}"
        )
    stub_vols = parse_apfuse_info(stdout.decode(errors="replace"))
    stub_groups = {v.group for v in stub_vols if v.group}
    if vgid not in stub_groups:
        raise OwnerError(f"{stub_device} does not contain volume group {vgid}")
    stub_preboot = [v for v in stub_vols if v.role.startswith("preboot")]
    if not stub_preboot:
        raise OwnerError(f"{stub_device} has no Preboot volume")

    stub_rec = read_preboot_owner_records(
        stub_device, stub_preboot[0].slot, vgid, apfuse=apfuse, run=run,
    )

    # Scan sibling APFS containers for macOS installs (unencrypted Preboot, plus
    # unencrypted Data dslocal when FileVault / hardware encryption is off).
    macos_devices: list[str] = []
    macos_crypto: dict[str, dict] = {}
    macos_admin_by_uuid: dict[str, dict] = {}
    macos_dslocal_by_uuid: dict[str, dict] = {}
    macos_all_by_uuid: dict[str, dict] = {}
    encrypted_data_flags: list[bool] = []

    for dev in other_apfs_devices:
        if dev == stub_device or dev == isc_device:
            continue
        r_rc, r_out, _ = run([apfuse, "info", dev])
        if r_rc != 0:
            continue
        vols = parse_apfuse_info(r_out.decode(errors="replace"))
        preboots = [v for v in vols if v.role.startswith("preboot")]
        datas = [v for v in vols if v.role.startswith("data") and v.group]
        systems = [v for v in vols if v.role.startswith("system") and v.group]
        if not (preboots and datas and systems):
            continue
        if _is_aurora_stub_container(dev, vols, apfuse=apfuse, run=run):
            continue
        macos_groups = sorted({v.group for v in datas if v.group})
        found_any_owner_data = False
        for mg in macos_groups:
            mrec = read_preboot_owner_records(dev, preboots[0].slot, mg, apfuse=apfuse, run=run)
            if mrec["crypto"]:
                found_any_owner_data = True
                for uid, info in mrec["crypto"].items():
                    macos_crypto.setdefault(uid, info)
            if mrec["admin"]:
                found_any_owner_data = True
                for uname, info in mrec["admin"].items():
                    macos_admin_by_uuid.setdefault(info["uuid"], {
                        "username": uname,
                        "real_name": info["real_name"],
                    })
            for uid, info in mrec["all_by_uuid"].items():
                macos_all_by_uuid.setdefault(uid, info)
        for dv in datas:
            if dv.encrypted is not None:
                encrypted_data_flags.append(dv.encrypted)
            if dv.encrypted is False:
                ds = read_unencrypted_dslocal_users(dev, dv.slot, apfuse=apfuse, run=run)
                for uid, info in ds.items():
                    macos_dslocal_by_uuid.setdefault(uid, info)
        if found_any_owner_data or macos_groups:
            macos_devices.append(dev)

    encrypted_data: bool | None = None
    if encrypted_data_flags:
        encrypted_data = all(encrypted_data_flags)

    # bputil in 1TR reads the stub volume group's Preboot var/db/AdminUserRecoveryInfo.plist.
    # If the stub itself has neither AdminUserRecoveryInfo nor CryptoUserInfo, refuse clearly
    # instead of staging a username that 1TR bputil will reject with "Unknown user".
    if not stub_rec["admin"] and not stub_rec["crypto"]:
        raise OwnerError(
            f"stub Preboot for volume group {vgid} on {stub_device} has no "
            "var/db/AdminUserRecoveryInfo.plist or CryptoUserInfo.plist; "
            "sync owner records with `aurora-stub owner-sync` before arming Recovery"
        )
    if not stub_rec["admin"]:
        raise OwnerError(
            f"stub Preboot for volume group {vgid} on {stub_device} is missing "
            "var/db/AdminUserRecoveryInfo.plist (required by bputil in Recovery); "
            "sync owner records with `aurora-stub owner-sync` first"
        )

    # Build verified owners: start from stub AdminUserRecoveryInfo, then enforce
    # every available cryptographic volume-owner authority (stub CryptoUserInfo and
    # macOS Preboot CryptoUserInfo) and short-name agreement across all sources.
    verified: list[OwnerAccount] = []
    seen_uuids: set[str] = set()
    for stub_name, stub_info in sorted(stub_rec["admin"].items()):
        uid = stub_info["uuid"]
        sources = ["stub-preboot:AdminUserRecoveryInfo"]
        real_name = stub_info["real_name"]

        if stub_rec["crypto"] is not None:
            if uid not in stub_rec["crypto"]:
                continue
            sc = stub_rec["crypto"][uid]
            if sc["username"] and sc["username"] != stub_name:
                raise OwnerError(
                    f"conflicting short names for owner {uid[:8]}… in stub Preboot: "
                    f"{stub_name!r} vs {sc['username']!r}"
                )
            sources.append("stub-preboot:CryptoUserInfo")
            real_name = real_name or sc["real_name"]

        if macos_crypto:
            if uid not in macos_crypto:
                continue
            mc = macos_crypto[uid]
            if mc["username"] and mc["username"] != stub_name:
                raise OwnerError(
                    f"conflicting short names for owner {uid[:8]}… between stub Preboot "
                    f"({stub_name!r}) and macOS CryptoUserInfo ({mc['username']!r})"
                )
            sources.append("macos-preboot:CryptoUserInfo")
            real_name = real_name or mc["real_name"]

        if uid in macos_admin_by_uuid:
            ma = macos_admin_by_uuid[uid]
            if ma["username"] != stub_name:
                raise OwnerError(
                    f"conflicting short names for owner {uid[:8]}… between stub Preboot "
                    f"({stub_name!r}) and macOS AdminUserRecoveryInfo ({ma['username']!r})"
                )
            sources.append("macos-preboot:AdminUserRecoveryInfo")
            real_name = real_name or ma["real_name"]

        if uid in macos_dslocal_by_uuid:
            ds = macos_dslocal_by_uuid[uid]
            if ds["username"] != stub_name:
                raise OwnerError(
                    f"conflicting short names for owner {uid[:8]}… between stub Preboot "
                    f"({stub_name!r}) and macOS Data dslocal ({ds['username']!r})"
                )
            sources.append("macos-data:dslocal")
            real_name = real_name or ds["real_name"]

        if uid in seen_uuids:
            raise OwnerError(f"duplicate owner UUID {uid[:8]}… in stub AdminUserRecoveryInfo.plist")
        seen_uuids.add(uid)
        verified.append(OwnerAccount(
            username=stub_name,
            uuid=uid,
            real_name=real_name,
            sources=tuple(sources),
        ))

    if not verified:
        raise OwnerError(
            f"no verified volume owner found for volume group {vgid}: "
            "stub Preboot AdminUserRecoveryInfo.plist did not match any active volume owner"
        )

    return OwnerDiscoveryResult(
        volume_group=vgid,
        stub_device=stub_device,
        isc_device=isc_device,
        local_policy_present=lp_active,
        local_policy_retired=lp_retired,
        macos_devices=tuple(macos_devices),
        encrypted_data_volume=encrypted_data,
        owners=tuple(sorted(verified, key=lambda o: o.username)),
    )


def choose_owner(
    result: OwnerDiscoveryResult,
    *,
    requested_username: str | None = None,
    interactive: bool = False,
    input_fn=input,
    out_fn=print,
) -> OwnerAccount:
    """Confirm or select one real owner account from `result`."""
    if not result.owners:
        raise OwnerError(f"no verified volume owners for volume group {result.volume_group}")

    by_name = {o.username: o for o in result.owners}
    valid_list = ", ".join(o.username for o in result.owners)

    if requested_username is not None:
        clean = validate_username(requested_username)
        if clean not in by_name:
            raise OwnerError(
                f"{clean!r} is not a verified volume owner for volume group "
                f"{result.volume_group} (verified owners: {valid_list})"
            )
        return by_name[clean]

    if len(result.owners) == 1:
        return result.owners[0]

    if not interactive:
        raise OwnerError(
            f"multiple verified volume owners found for volume group {result.volume_group} "
            f"({valid_list}); pass --owner <username> to choose one"
        )

    out_fn(f"Multiple verified owners found for volume group {result.volume_group}:")
    for idx, owner in enumerate(result.owners, start=1):
        label = f"{owner.username} ({owner.real_name})" if owner.real_name else owner.username
        out_fn(f"  {idx}) {label}")
    raw = input_fn("Select owner number or username: ").strip()
    if raw.isdigit():
        pos = int(raw)
        if 1 <= pos <= len(result.owners):
            return result.owners[pos - 1]
    if raw in by_name:
        return by_name[raw]
    raise OwnerError(f"invalid owner selection {raw!r}; expected one of: {valid_list}")


def validate_stage1_job(job: dict) -> dict:
    """Validate a username-only Stage 1 ESP job dict. Refuses any secret field."""
    if not isinstance(job, dict):
        raise OwnerError("stage1 job must be a JSON object")
    for key in job:
        if key not in ALLOWED_JOB_KEYS:
            raise OwnerError(f"stage1 job contains disallowed key: {key!r}")
        low = key.lower()
        if any(bad in low for bad in FORBIDDEN_KEY_SUBSTRINGS):
            raise OwnerError(f"stage1 job must never contain secret/credential key: {key!r}")
    if job.get("schema_version") != JOB_SCHEMA_VERSION:
        raise OwnerError(f"unsupported stage1 job schema_version: {job.get('schema_version')!r}")
    vgid = normalize_uuid(job.get("volume_group_uuid"))
    if not vgid:
        raise OwnerError("stage1 job has invalid volume_group_uuid")
    owner_uuid = normalize_uuid(job.get("owner_uuid"))
    if not owner_uuid:
        raise OwnerError("stage1 job has invalid owner_uuid")
    owner_username = validate_username(job.get("owner_username"))
    vol_name = job.get("volume_name")
    if not isinstance(vol_name, str) or not vol_name.strip() or "\x00" in vol_name or "\n" in vol_name:
        raise OwnerError("stage1 job has invalid volume_name")
    obj = job.get("stage1_object")
    if not isinstance(obj, str) or not SAFE_OBJECT_NAME_RE.fullmatch(obj) or ".." in obj.split("/"):
        raise OwnerError(f"stage1 job has invalid stage1_object: {obj!r}")
    sha = job.get("stage1_sha256")
    if not isinstance(sha, str) or not SHA256_RE.fullmatch(sha):
        raise OwnerError("stage1 job has invalid stage1_sha256")
    if "bputil_flags" in job and job["bputil_flags"] is not None:
        if not isinstance(job["bputil_flags"], str) or not SAFE_BPUTIL_FLAGS_RE.fullmatch(job["bputil_flags"]):
            raise OwnerError(f"stage1 job has invalid bputil_flags: {job['bputil_flags']!r}")
    if "compress" in job and not isinstance(job["compress"], bool):
        raise OwnerError("stage1 job compress must be boolean")

    out = {
        "schema_version": JOB_SCHEMA_VERSION,
        "volume_group_uuid": vgid,
        "volume_name": vol_name.strip(),
        "owner_username": owner_username,
        "owner_uuid": owner_uuid,
        "stage1_object": obj,
        "stage1_sha256": sha,
        "staged_at": str(job.get("staged_at") or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")),
    }
    if job.get("bputil_flags"):
        out["bputil_flags"] = job["bputil_flags"]
    if "compress" in job:
        out["compress"] = job["compress"]
    return out


def write_stage1_job(
    esp_dir: str | Path,
    *,
    volume_group: str,
    volume_name: str,
    owner: OwnerAccount,
    stage1_object: str,
    stage1_sha256: str,
    bputil_flags: str | None = None,
    compress: bool = False,
) -> Path:
    """Atomically stage a username-only Stage 1 job JSON on the ESP."""
    payload = {
        "schema_version": JOB_SCHEMA_VERSION,
        "volume_group_uuid": volume_group,
        "volume_name": volume_name,
        "owner_username": owner.username,
        "owner_uuid": owner.uuid,
        "stage1_object": stage1_object,
        "stage1_sha256": stage1_sha256.lower(),
        "staged_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "compress": bool(compress),
    }
    if bputil_flags:
        payload["bputil_flags"] = bputil_flags
    validated = validate_stage1_job(payload)

    dest_dir = Path(esp_dir)
    dest = dest_dir / "stage1-job.json"
    try:
        dest_dir.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        raise OwnerError(f"Cannot save the job at {dest}. Check the EFI partition and retry. {exc}") from exc
    data = (json.dumps(validated, indent=2, sort_keys=True) + "\n").encode("utf-8")
    with stage1_job_writer_lock(dest_dir) as dfd:
        refuse_dropped_compression(dest, validated, dfd)
        return _publish_stage1_job(dest_dir, data, dfd)


def _publish_stage1_job(directory: Path, data: bytes, dfd: int) -> Path:
    """Return only after the renamed job has been flushed and read back."""
    if sys.platform == "linux":
        try:
            import ctypes
            syncfs = ctypes.CDLL(None, use_errno=True).syncfs
        except (ImportError, AttributeError, OSError) as exc:
            raise OwnerError("Cannot flush the EFI partition on this system. No job was written.") from exc

    previous = None
    dest = directory / "stage1-job.json"
    tmp = f".{dest.name}.tmp.{secrets.token_hex(8)}"
    rename_attempted = False
    try:
        # Keep writing through the descriptor we locked. Reopening the path
        # after the prior-job check could publish on a replacement volume.
        if not os.path.samestat(os.fstat(dfd), directory.stat()):
            raise OSError("the destination directory changed")
        if sys.platform == "linux":
            # FAT frees the old job's clusters once nothing holds the file. Hold
            # it until the new entry is on disk: the two writes have no order.
            try:
                previous = os.open(dest.name, os.O_PATH | os.O_NOFOLLOW, dir_fd=dfd)
            except FileNotFoundError:
                pass
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644, dir_fd=dfd)
        try:
            with os.fdopen(fd, "wb") as fh:
                fh.write(data)
                fh.flush()
                os.fsync(fh.fileno())
            # A failed rename can still have made the new job visible.
            rename_attempted = True
            os.replace(tmp, dest.name, src_dir_fd=dfd, dst_dir_fd=dfd)
        except BaseException:
            # The temporary name may already be gone. Keep the original error.
            with suppress(OSError):
                os.unlink(tmp, dir_fd=dfd)
            raise

        # Flush the whole filesystem first. On Linux FAT, a reset after
        # directory fsync alone can leave a readable job on a free cluster.
        # Only the directory fsync also flushes the disk's own cache there.
        def flush():
            if sys.platform == "linux" and syncfs(dfd) != 0:
                code = ctypes.get_errno()
                raise OSError(code, os.strerror(code))
            os.fsync(dfd)

        flush()
        if previous is not None:
            held, previous = previous, None
            os.close(held)
            flush()
        if not os.path.samestat(os.fstat(dfd), directory.stat()):
            raise OSError("the destination directory changed")
        with dest.open("rb") as fh:
            if fh.read(len(data) + 1) != data:
                raise OSError("the saved job differs from the staged bytes")
            if not os.path.samestat(os.fstat(fh.fileno()), os.stat(dest.name, dir_fd=dfd)):
                raise OSError("the saved job changed during readback")
        if not os.path.samestat(os.fstat(dfd), directory.stat()):
            raise OSError("the destination directory changed during readback")
    except OSError as exc:
        if rename_attempted:
            raise OwnerError(
                f"Cannot verify the saved job at {dest}. It may have changed. "
                f"Stay in Linux and check the EFI partition before retrying. {exc}"
            ) from exc
        raise OwnerError(f"Cannot save the job at {dest}. Check the EFI partition and retry. {exc}") from exc
    finally:
        if previous is not None:
            os.close(previous)
    return dest


@contextmanager
def stage1_job_writer_lock(dest_dir: Path):
    """Hold an exclusive lock on the job directory while one writer publishes.

    The lock is on the directory, not the job file: os.replace() swaps the job
    inode, so a lock on the old file would not stop a second writer. A writer
    that finds the lock held stops with the existing job unchanged and can retry.
    Closing the descriptor releases the lock, also after an error.
    """
    flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
    try:
        fd = os.open(dest_dir, flags)
    except OSError as exc:
        raise OwnerError(
            f"Cannot open the Stage 1 job directory {dest_dir}: {exc}. No job was written."
        ) from exc
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            if exc.errno in (errno.EWOULDBLOCK, errno.EAGAIN):
                raise OwnerError(
                    f"Another Stage 1 job writer is using {dest_dir}. "
                    "The existing job was not changed. Retry when it has finished."
                ) from exc
            raise OwnerError(
                f"Cannot lock the Stage 1 job directory {dest_dir}: {exc}. No job was written."
            ) from exc
        yield fd
    finally:
        os.close(fd)


def refuse_dropped_compression(dest: Path, job: dict, dfd: int) -> None:
    """Refuse to replace a compressed job for the same object with an uncompressed one.

    The previous publication chose compression for this exact object, group and
    volume. Omitting it on a later publication would leave Recovery planning an
    uncompressed enrollment, so stop and keep the previous job unchanged.
    """
    if job.get("compress") is True:
        return
    try:
        # A temporary mount change can hide the job during just this read.
        # Use the same directory descriptor as the subsequent rename.
        previous = read_stage1_job(dest, dir_fd=dfd)
    except (FileNotFoundError, OwnerError):
        # Missing and known-invalid jobs retain the existing behavior.
        return
    except OSError as exc:
        raise OwnerError(
            f"Cannot read the existing Stage 1 job {dest}: {exc}. "
            "No job was written. Check the EFI partition before retrying."
        ) from exc
    same_object = all(
        previous.get(key) == job.get(key)
        for key in ("volume_group_uuid", "volume_name", "stage1_object")
    ) and str(previous.get("stage1_sha256")).lower() == str(job.get("stage1_sha256")).lower()
    if same_object and previous.get("compress") is True:
        raise OwnerError(
            f"the existing Stage 1 job {dest} enrolls this object with compression; "
            "stage it again with --compress (the existing job was not changed)"
        )


def read_stage1_job(path: str | Path, *, dir_fd: int | None = None) -> dict:
    """Read and validate a staged ESP username-only job file."""
    if dir_fd is None:
        raw = Path(path).read_bytes()
    else:
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        fd = os.open(Path(path).name, flags, dir_fd=dir_fd)
        with os.fdopen(fd, "rb") as fh:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError("the existing job is not a regular file")
            raw = fh.read(65537)
    if len(raw) > 65536:
        raise OwnerError(f"stage1 job {path} is too large")
    try:
        data = json.loads(raw.decode("utf-8"))
    except Exception as e:
        raise OwnerError(f"invalid JSON in stage1 job {path}: {e}") from e
    return validate_stage1_job(data)


def discover_live_partitions(run=_default_run) -> tuple[str | None, list[str]]:
    """Return (isc_device, [apfs_devices...]) from `lsblk -rnpo NAME,PARTTYPE`."""
    rc, stdout, stderr = run(["lsblk", "-rnpo", "NAME,PARTTYPE"])
    if rc != 0:
        raise OwnerError(f"lsblk failed: {stderr.decode(errors='replace').strip()}")
    isc_dev = None
    apfs_devs: list[str] = []
    for line in stdout.decode(errors="replace").splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        dev, pt = parts[0], parts[1].lower()
        if pt == ISC_TYPE:
            isc_dev = dev
        elif pt == APFS_TYPE:
            apfs_devs.append(dev)
    return isc_dev, apfs_devs


def read_chosen_vgid(chosen_dir: str = CHOSEN) -> str:
    for prefix in ("aurora,", "asahi,", ""):
        p = Path(chosen_dir) / f"{prefix}apfs-preboot-uuid"
        if p.exists():
            vgid = normalize_uuid(p.read_bytes().rstrip(b"\0").decode(errors="replace"))
            if vgid:
                return vgid
    raise OwnerError("cannot read active volume group UUID from device tree /chosen")


def find_stub_device(
    vgid: str,
    apfs_devices: list[str],
    *,
    apfuse: str = "apfuse",
    run=_default_run,
) -> str:
    matches = []
    for dev in apfs_devices:
        rc, stdout, _ = run([apfuse, "info", dev])
        if rc != 0:
            continue
        vols = parse_apfuse_info(stdout.decode(errors="replace"))
        if any(v.group == vgid for v in vols):
            matches.append(dev)
    if len(matches) != 1:
        raise OwnerError(
            f"expected exactly 1 APFS container with volume group {vgid}, found {len(matches)}"
        )
    return matches[0]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="aurora-owner",
        description="Read-only machine-owner discovery and username-only ESP job staging",
    )
    parser.add_argument("--apfuse", default="apfuse")
    parser.add_argument("--isc", help="iSCPreboot partition (auto-detected if omitted)")
    parser.add_argument("--stub", help="Aurora stub APFS partition (auto-detected if omitted)")
    parser.add_argument("--volume-group", help="Stub APFS volume group UUID (auto-detected from DT if omitted)")
    sub = parser.add_subparsers(dest="command", required=True)

    p_disc = sub.add_parser("discover", help="Discover verified machine-owner accounts read-only")
    p_disc.add_argument("--json", action="store_true", dest="as_json")
    p_disc.add_argument("--owner", help="Verify that this username is a real owner")
    p_disc.add_argument("--require-local-policy", action="store_true")

    p_stage = sub.add_parser("stage-job", help="Stage a username-only Stage 1 job JSON on the ESP")
    p_stage.add_argument("--esp-dir", default="/boot/efi/aurora")
    p_stage.add_argument("--volume-name", required=True)
    p_stage.add_argument("--owner", help="Chosen owner username (verified against discovered owners)")
    p_stage.add_argument("--stage1-object", required=True)
    p_stage.add_argument("--stage1-sha256", required=True)
    p_stage.add_argument("--bputil-flags")
    p_stage.add_argument("--compress", action="store_true")
    p_stage.add_argument("--require-local-policy", action="store_true")

    args = parser.parse_args(argv)
    isc_dev, apfs_devs = discover_live_partitions()
    if args.isc:
        isc_dev = args.isc
    vgid = normalize_uuid(args.volume_group) if args.volume_group else read_chosen_vgid()
    if not vgid:
        raise OwnerError(f"invalid --volume-group: {args.volume_group!r}")
    stub_dev = args.stub or find_stub_device(vgid, apfs_devs, apfuse=args.apfuse)

    result = discover_volume_group_owners(
        stub_dev,
        vgid,
        isc_device=isc_dev,
        other_apfs_devices=apfs_devs,
        apfuse=args.apfuse,
        require_local_policy=args.require_local_policy,
    )

    if args.command == "discover":
        selected = None
        if args.owner is not None:
            selected = choose_owner(result, requested_username=args.owner, interactive=False)
        if args.as_json:
            out = result.to_dict()
            if selected is not None:
                out["selected_owner"] = selected.to_dict()
            print(json.dumps(out, indent=2, sort_keys=True))
        else:
            print(f"Volume group     {result.volume_group} ({result.stub_device})")
            lp_state = "present" if result.local_policy_present else ("retired" if result.local_policy_retired else "absent")
            print(f"LocalPolicy      {lp_state}")
            for owner in result.owners:
                extra = f" ({owner.real_name})" if owner.real_name else ""
                print(f"Verified owner   {owner.username}{extra} [{owner.uuid}] ({', '.join(owner.sources)})")
            if selected is not None:
                print(f"Confirmed owner  {selected.username}")
        return 0

    if args.command == "stage-job":
        owner = choose_owner(
            result,
            requested_username=args.owner,
            interactive=sys.stdin.isatty(),
        )
        path = write_stage1_job(
            args.esp_dir,
            volume_group=result.volume_group,
            volume_name=args.volume_name,
            owner=owner,
            stage1_object=args.stage1_object,
            stage1_sha256=args.stage1_sha256,
            bputil_flags=args.bputil_flags,
            compress=args.compress,
        )
        print(f"Staged username-only Stage 1 job for owner {owner.username} at {path}")
        return 0

    return 2


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except OwnerError as e:
        print(f"aurora-owner: {e}", file=sys.stderr)
        raise SystemExit(1)
