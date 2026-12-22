#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Read-only verifier for composed Stage 2 boot objects on an ESP or payload ZIP.

Package managers can return success even when a Stage 2 trigger kept an older
boot image on the EFI system partition (for example, Debian's update-aura
postinst logs a warning and exits 0). This tool inspects the actual Stage 2
files on the ESP (or inside a fresh install payload archive) and compares the
embedded Aura Stage 2, board device trees, and decompressed U-Boot payload
against the installed boot files or an expected U-Boot commit.
"""

import argparse
from dataclasses import dataclass
import hashlib
import io
import json
from pathlib import Path
import re
import runpy
import struct
import sys
import zipfile
import zlib

FDT_MAGIC = b"\xd0\x0d\xfe\xed"
FDT_BEGIN_NODE = 1
FDT_END_NODE = 2
FDT_PROP = 3
FDT_NOP = 4
FDT_END = 9

ENFORCED_STAGE2 = b"AURORA-S2-ENF01\x00"
RECORD_SIZE = 4096

AURA_VERSION_MARKER = b"##aura_ver##"
AURA_VERSION_TEXT = re.compile(rb"[A-Za-z0-9._+-]+")
UBOOT_BANNER = re.compile(
    rb"U-Boot (\d{4}\.\d{2}[^\0()]*) \(([A-Z][a-z]{2} [ 0-9]\d \d{4} - \d{2}:\d{2}:\d{2}) ([+-]\d{4})\)"
)
UBOOT_SOURCE = re.compile(
    r"-aurora-src\.(\d{14})(?:-g([0-9a-f]{7,40}))?(?![0-9a-zA-Z])"
)
UBOOT_GIT_COMMIT = re.compile(r"-g([0-9a-f]{7,40})(?:-dirty)?(?![0-9a-zA-Z])")

DEFAULT_ESP = Path("/boot/efi")
DEFAULT_INSTALLED_UBOOT = Path("/usr/lib/aurora-boot/u-boot-nodtb.bin")
DEFAULT_INSTALLED_AURA = Path("/usr/lib/aurora-boot/aura.bin")
DEFAULT_CHOSEN_DIR = Path("/proc/device-tree/chosen")
DEFAULT_COMPATIBLE_PATH = Path("/proc/device-tree/compatible")
STANDARD_STAGE2_PATHS = ("m1n1/boot.bin", "m1n1/boot-ctxr.bin")


class VerificationError(RuntimeError):
    """Raised when a Stage 2 image or archive member cannot be parsed."""


@dataclass(frozen=True)
class OwnerVerification:
    """Independent trust inputs. Never source keys or verifier code from a candidate."""

    public: bytes
    template: bytes
    seeded_uboot_sha256: str
    minimum: int
    tools: dict

    @classmethod
    def load(cls, aura_dir: Path, public: Path, template: Path, seeded_uboot: Path, minimum: int):
        if not 1 <= minimum <= 0xffffffff:
            raise VerificationError("expected a positive 32-bit --min-secver")
        key = _read_regular_file(public)
        if len(key) != 32:
            raise VerificationError("expected a raw 32-byte owner public key")
        head = _read_regular_file(template)
        if head.count(ENFORCED_STAGE2) != 1:
            raise VerificationError("expected an independently trusted enforcing aura.bin")
        uboot = _read_regular_file(seeded_uboot)
        _require_seed_region(uboot)
        # Same trusted Aura tool as aurora-secboot. No signing or private key
        # access here. Loading the installed module is opt-in, even on an ESP.
        verifier = aura_dir / "tools/owner_secboot_sign.py"
        if not verifier.is_symlink() and not verifier.exists():
            verifier = aura_dir / "tools/secboot_sign.py"
        if verifier.is_symlink() or not verifier.is_file():
            raise VerificationError(f"{verifier}: expected a trusted Aura verification tool")
        try:
            tools = runpy.run_path(str(verifier))
        except (ImportError, SyntaxError, SystemExit) as exc:
            raise VerificationError(f"{verifier}: cannot load Aura verifier: {exc}") from exc
        if (tools.get("ENFORCED_STAGE2") != ENFORCED_STAGE2
                or tools.get("RECORD_SIZE") != RECORD_SIZE or tools.get("FORM_IMAGE") != 2
                or not all(callable(tools.get(name)) for name in
                           ("payload_region", "check_record", "verify_enforced_payloads"))):
            raise VerificationError(f"{verifier}: Aura verifier lacks enforcing payload support")
        return cls(key, head, hashlib.sha256(uboot).hexdigest(), minimum, tools)

    def verify(self, data: bytes, body: bytes) -> int:
        """Check both signatures and the exact build before inspecting any DTBs."""
        trailer = data[len(body):-16]
        if (len(trailer) != RECORD_SIZE or trailer[:12] != b"aura_sig" + struct.pack("<I", RECORD_SIZE)
                or any(trailer[116:])):
            raise VerificationError("missing or malformed Stage 2 image signature")
        if (not body.startswith(self.template)
                or self.tools["payload_region"](body) != body[len(self.template):]):
            raise VerificationError("Stage 2 executable differs from the trusted Aura template")
        try:
            verdict, version, _ = self.tools["check_record"](
                self.public, trailer, body, self.tools["FORM_IMAGE"])
            if verdict != "verified" or type(version) is not int or version < self.minimum:
                raise VerificationError("Stage 2 image signature or security version rejected")
            if self.tools["verify_enforced_payloads"](body, self.public, version) is not True:
                raise VerificationError("Stage 2 payload signature rejected")
        except (ValueError, TypeError, struct.error, OverflowError) as exc:
            raise VerificationError(f"cannot verify owner-signed Stage 2: {exc}") from exc
        return version


def _require_seed_region(uboot: bytes) -> None:
    """Reject an empty package template, even if it matches the candidate."""
    marker = b"AURORA-UEFI-SEED"
    at = uboot.find(marker)
    start = at + 32 - 16384
    if (uboot.count(marker) != 1 or start < 0 or at + 32 > len(uboot)
            or struct.unpack_from("<II", uboot, at + len(marker)) != (16384, 1)):
        raise VerificationError("expected a unique U-Boot Secure Boot seed region")
    reserved, magic, length, crc = struct.unpack_from("<QQII", uboot, start)
    if (reserved or magic != 0x0161566966456255 or not 24 < length <= 16384 - 32
            or zlib.crc32(uboot[start + 24:start + length]) != crc):
        raise VerificationError("expected a trusted, already seeded U-Boot image")


@dataclass(frozen=True)
class Stage2Summary:
    source: str
    size_bytes: int
    file_sha256: str
    loaded_sha256: str
    has_signature_trailer: bool
    owner_security_version: int | None
    aura_size_bytes: int
    aura_sha256: str
    aura_version: str | None
    dtb_count: int
    board_compatibles: tuple[str, ...]
    uboot_size_bytes: int
    uboot_sha256: str
    uboot_banner: str | None
    uboot_version: str | None
    uboot_build_date: str | None
    uboot_source_timestamp: str | None
    uboot_commit: str | None

    def to_dict(self) -> dict:
        return {
            "source": self.source,
            "size_bytes": self.size_bytes,
            "file_sha256": self.file_sha256,
            "loaded_sha256": self.loaded_sha256,
            "has_signature_trailer": self.has_signature_trailer,
            "owner_security_version": self.owner_security_version,
            "aura_size_bytes": self.aura_size_bytes,
            "aura_sha256": self.aura_sha256,
            "aura_version": self.aura_version,
            "dtb_count": self.dtb_count,
            "board_compatibles": list(self.board_compatibles),
            "uboot_size_bytes": self.uboot_size_bytes,
            "uboot_sha256": self.uboot_sha256,
            "uboot_banner": self.uboot_banner,
            "uboot_version": self.uboot_version,
            "uboot_build_date": self.uboot_build_date,
            "uboot_source_timestamp": self.uboot_source_timestamp,
            "uboot_commit": self.uboot_commit,
        }


def strip_aura_sig_trailer(image: bytes) -> tuple[bytes, bool]:
    """Return the measured Stage 2 body without its optional AURSIGT1 trailer."""
    if len(image) >= 16 and image[-8:] == b"AURSIGT1":
        offset = int.from_bytes(image[-16:-8], "little")
        if offset < len(image) - 16 and image[offset : offset + 8] == b"aura_sig":
            return image[:offset], True
    return image, False


def extract_aura_version(aura_bytes: bytes) -> str | None:
    """Read the ##aura_ver## marker from an Aura Stage 2 image."""
    start = aura_bytes.find(AURA_VERSION_MARKER)
    if start < 0:
        return None
    start += len(AURA_VERSION_MARKER)
    end = aura_bytes.find(b"\x00", start, start + 129)
    if end < 0:
        return None
    tag = aura_bytes[start:end]
    return tag.decode("ascii") if AURA_VERSION_TEXT.fullmatch(tag) else None


def parse_fdt_root_compatibles(blob: bytes) -> tuple[str, ...]:
    """Extract the root node's compatible string list from one FDT blob."""
    if len(blob) < 40 or blob[:4] != FDT_MAGIC:
        raise VerificationError("invalid FDT header")
    (
        totalsize,
        off_struct,
        off_strings,
        _off_rsvmap,
        _version,
        _last_comp,
        _boot_cpu,
        size_strings,
        size_struct,
    ) = struct.unpack_from(">9I", blob, 4)
    if (
        totalsize < 40
        or totalsize > len(blob)
        or off_struct + size_struct > totalsize
        or off_strings + size_strings > totalsize
        or off_struct % 4 != 0
    ):
        raise VerificationError("FDT header bounds exceed blob")

    struct_end = off_struct + size_struct
    strings_end = off_strings + size_strings
    pos = off_struct
    depth = 0
    compatibles: list[str] = []

    while pos + 4 <= struct_end:
        (token,) = struct.unpack_from(">I", blob, pos)
        pos += 4
        if token == FDT_NOP:
            continue
        if token == FDT_END:
            break
        if token == FDT_BEGIN_NODE:
            nul = blob.find(b"\x00", pos, struct_end)
            if nul < 0:
                raise VerificationError("unterminated FDT node name")
            depth += 1
            pos = (nul + 1 + 3) & ~3
            if depth > 1:
                break
            continue
        if token == FDT_END_NODE:
            depth -= 1
            if depth <= 0:
                break
            continue
        if token == FDT_PROP:
            if pos + 8 > struct_end:
                raise VerificationError("truncated FDT property header")
            prop_len, nameoff = struct.unpack_from(">II", blob, pos)
            pos += 8
            if pos + prop_len > struct_end:
                raise VerificationError("truncated FDT property value")
            value = blob[pos : pos + prop_len]
            pos = (pos + prop_len + 3) & ~3
            if depth == 1:
                name_start = off_strings + nameoff
                name_end = blob.find(b"\x00", name_start, strings_end)
                if name_end < 0:
                    raise VerificationError("unterminated FDT property name")
                if blob[name_start:name_end] == b"compatible":
                    for item in value.split(b"\x00"):
                        if item:
                            compatibles.append(item.decode("ascii", "replace"))
            continue
        raise VerificationError(f"unknown FDT token {token:#x}")

    return tuple(compatibles)


def parse_uboot_banner(uboot_bytes: bytes) -> tuple[str | None, str | None, str | None, str | None, str | None]:
    """Return (full_banner, version, build_date, source_timestamp, commit)."""
    match = UBOOT_BANNER.search(uboot_bytes)
    if not match:
        return None, None, None, None, None
    full_banner = match.group(0).decode("ascii", "replace")
    version = match.group(1).decode("ascii", "replace")
    build_date = f"{match.group(2).decode('ascii', 'replace')} {match.group(3).decode('ascii', 'replace')}"
    src_match = UBOOT_SOURCE.search(version)
    source_ts = src_match.group(1) if src_match else None
    commit = src_match.group(2) if src_match and src_match.group(2) else None
    if commit is None:
        git_match = UBOOT_GIT_COMMIT.search(version)
        if git_match:
            commit = git_match.group(1)
    return full_banner, version, build_date, source_ts, commit


def inspect_stage2_bytes(data: bytes, *, source: str = "<memory>",
                         owner: OwnerVerification | None = None) -> Stage2Summary:
    """Parse a composed Stage 2 image (Aura + appended DTBs + gzipped U-Boot)."""
    if not data:
        raise VerificationError(f"{source}: empty Stage 2 image")
    file_sha = hashlib.sha256(data).hexdigest()
    body, has_sig = strip_aura_sig_trailer(data)
    loaded_sha = hashlib.sha256(body).hexdigest()

    # The inner record belongs to the measured body but not to aura.bin.
    # With an enforcing template the DTBs must begin at the exact payload
    # boundary. A later embedded FDT must not stand in for the actual chain.
    version = None
    if owner is not None:
        try:
            version = owner.verify(data, body)
        except VerificationError as exc:
            raise VerificationError(f"{source}: {exc}") from exc
        start = len(owner.template) + RECORD_SIZE
    else:
        if ENFORCED_STAGE2 in body:
            raise VerificationError(f"{source}: enforcing Stage 2 needs --owner-public-key")
        start = body.find(FDT_MAGIC)
    dtb_blobs: list[bytes] = []
    gzip_offset = -1
    aura_end = -1
    while start >= 0:
        blobs: list[bytes] = []
        offset = start
        while body[offset : offset + 4] == FDT_MAGIC:
            if offset + 8 > len(body):
                break
            fdt_size = int.from_bytes(body[offset + 4 : offset + 8], "big")
            if fdt_size < 40 or offset + fdt_size > len(body):
                break
            blobs.append(body[offset : offset + fdt_size])
            offset += fdt_size
        if blobs and body[offset : offset + 2] == b"\x1f\x8b":
            dtb_blobs = blobs
            aura_end = len(owner.template) if owner else start
            gzip_offset = offset
            break
        if owner is not None:
            break
        start = body.find(FDT_MAGIC, start + 1)

    if not dtb_blobs or gzip_offset < 0:
        raise VerificationError(
            f"{source}: missing composed Stage 2 chain (Aura + FDT DTB(s) + gzipped U-Boot)"
        )

    aura_bytes = body[:aura_end]
    if not aura_bytes:
        raise VerificationError(f"{source}: missing Aura Stage 2 prefix before DTBs")

    compatibles: list[str] = []
    seen_compat: set[str] = set()
    for blob in dtb_blobs:
        for compat in parse_fdt_root_compatibles(blob):
            if compat not in seen_compat:
                seen_compat.add(compat)
                compatibles.append(compat)

    try:
        decomp = zlib.decompressobj(16 + zlib.MAX_WBITS)
        uboot_bytes = decomp.decompress(body[gzip_offset:]) + decomp.flush()
    except zlib.error as exc:
        raise VerificationError(f"{source}: corrupt gzipped U-Boot payload: {exc}") from exc
    if not decomp.eof or not uboot_bytes:
        raise VerificationError(f"{source}: truncated or empty gzipped U-Boot payload")

    if owner and hashlib.sha256(uboot_bytes).hexdigest() != owner.seeded_uboot_sha256:
        raise VerificationError(f"{source}: U-Boot differs from the trusted seeded image")

    full_banner, uboot_version, build_date, source_ts, commit = parse_uboot_banner(uboot_bytes)

    return Stage2Summary(
        source=source,
        size_bytes=len(data),
        file_sha256=file_sha,
        loaded_sha256=loaded_sha,
        has_signature_trailer=has_sig,
        owner_security_version=version,
        aura_size_bytes=len(aura_bytes),
        aura_sha256=hashlib.sha256(aura_bytes).hexdigest(),
        aura_version=extract_aura_version(aura_bytes),
        dtb_count=len(dtb_blobs),
        board_compatibles=tuple(compatibles),
        uboot_size_bytes=len(uboot_bytes),
        uboot_sha256=hashlib.sha256(uboot_bytes).hexdigest(),
        uboot_banner=full_banner,
        uboot_version=uboot_version,
        uboot_build_date=build_date,
        uboot_source_timestamp=source_ts,
        uboot_commit=commit,
    )


def normalize_board_compatible(board: str | None) -> str | None:
    if not board:
        return None
    cleaned = board.strip().lower()
    if not cleaned:
        return None
    return cleaned if "," in cleaned else f"apple,{cleaned}"


def detect_running_board(compatible_path: Path = DEFAULT_COMPATIBLE_PATH) -> str | None:
    try:
        raw = compatible_path.read_bytes()
    except OSError:
        return None
    first = raw.split(b"\x00", 1)[0].decode("ascii", "replace").strip().lower()
    return first or None


def detect_active_stage2_path(chosen_dir: Path = DEFAULT_CHOSEN_DIR) -> str | None:
    """Read Stage 1's reported Stage 2 ESP path from the running device tree."""
    for prop in ("aurora,stage2-path", "asahi,stage2-path"):
        path = chosen_dir / prop
        try:
            raw = path.read_bytes().split(b"\x00", 1)[0].decode("ascii", "replace").strip()
        except OSError:
            continue
        cleaned = raw.lstrip("/")
        if cleaned:
            return cleaned
    return None


def _read_regular_file(path: Path) -> bytes:
    if path.is_symlink():
        raise VerificationError(f"{path}: refusing symlink")
    if not path.is_file():
        raise VerificationError(f"{path}: missing regular file")
    return path.read_bytes()


def evaluate_summary(
    summary: Stage2Summary,
    *,
    expected_board: str | None = None,
    installed_uboot: Path | None = None,
    installed_aura: Path | None = None,
    expected_uboot_commit: str | None = None,
    expected_uboot_sha256: str | None = None,
    forbid_uboot_commits: tuple[str, ...] = (),
) -> list[str]:
    """Return a list of verification failures for one parsed Stage 2 image."""
    errors: list[str] = []

    if summary.uboot_banner is None:
        errors.append(f"{summary.source}: decompressed U-Boot payload lacks a U-Boot version banner")

    board_compat = normalize_board_compatible(expected_board)
    if board_compat is not None and board_compat not in summary.board_compatibles:
        errors.append(
            f"{summary.source}: missing board DTB compatible {board_compat!r} "
            f"(found {list(summary.board_compatibles)[:6]})"
        )

    if installed_uboot is not None:
        try:
            pkg_uboot = _read_regular_file(installed_uboot)
        except (OSError, VerificationError) as exc:
            errors.append(f"{summary.source}: cannot read installed U-Boot {installed_uboot}: {exc}")
        else:
            pkg_sha = hashlib.sha256(pkg_uboot).hexdigest()
            if summary.uboot_sha256 != pkg_sha:
                pkg_banner, _, _, _, pkg_commit = parse_uboot_banner(pkg_uboot)
                errors.append(
                    f"{summary.source}: ESP U-Boot ({summary.uboot_sha256[:12]}, "
                    f"commit={summary.uboot_commit or 'unknown'}, banner={summary.uboot_banner or 'none'}) "
                    f"does not match installed {installed_uboot} ({pkg_sha[:12]}, "
                    f"commit={pkg_commit or 'unknown'}, banner={pkg_banner or 'none'}); "
                    "re-run update-aura and verify again"
                )

    if installed_aura is not None:
        try:
            pkg_aura = _read_regular_file(installed_aura)
        except (OSError, VerificationError) as exc:
            errors.append(f"{summary.source}: cannot read installed Aura {installed_aura}: {exc}")
        else:
            pkg_sha = hashlib.sha256(pkg_aura).hexdigest()
            if summary.aura_sha256 != pkg_sha:
                pkg_ver = extract_aura_version(pkg_aura)
                errors.append(
                    f"{summary.source}: ESP Aura Stage 2 ({summary.aura_sha256[:12]}, "
                    f"version={summary.aura_version or 'unknown'}) does not match installed "
                    f"{installed_aura} ({pkg_sha[:12]}, version={pkg_ver or 'unknown'}); "
                    "re-run update-aura and verify again"
                )

    if expected_uboot_commit:
        want = expected_uboot_commit.strip().lower()
        got = (summary.uboot_commit or "").lower()
        if not got or not (got.startswith(want) or want.startswith(got)):
            errors.append(
                f"{summary.source}: expected U-Boot commit prefix {want!r}, "
                f"found {summary.uboot_commit or 'unknown'!r} ({summary.uboot_banner or 'no banner'})"
            )

    if expected_uboot_sha256:
        want_sha = expected_uboot_sha256.strip().lower().removeprefix("sha256:")
        if not re.fullmatch(r"[0-9a-f]{64}", want_sha):
            errors.append(f"{summary.source}: invalid --expected-uboot-sha256 {expected_uboot_sha256!r}")
        elif summary.uboot_sha256 != want_sha:
            errors.append(
                f"{summary.source}: expected decompressed U-Boot SHA-256 {want_sha}, "
                f"found {summary.uboot_sha256} (commit={summary.uboot_commit or 'unknown'})"
            )

    for forbidden in forbid_uboot_commits:
        bad = forbidden.strip().lower()
        got = (summary.uboot_commit or "").lower()
        if bad and got and (got.startswith(bad) or bad.startswith(got)):
            errors.append(
                f"{summary.source}: ESP still carries forbidden stale U-Boot commit {got!r} "
                f"({summary.uboot_banner or 'no banner'})"
            )

    return errors


def verify_esp(
    esp_root: Path,
    *,
    owner: OwnerVerification | None = None,
    installed_uboot: Path | None = None,
    installed_aura: Path | None = None,
    expected_board: str | None = None,
    expected_uboot_commit: str | None = None,
    expected_uboot_sha256: str | None = None,
    forbid_uboot_commits: tuple[str, ...] = (),
    chosen_dir: Path = DEFAULT_CHOSEN_DIR,
    compatible_path: Path = DEFAULT_COMPATIBLE_PATH,
    require_installed_match: bool = True,
) -> dict:
    """Inspect all present Stage 2 targets on an ESP and evaluate them."""
    errors: list[str] = []
    if not esp_root.is_dir():
        return {
            "ok": False,
            "esp": str(esp_root),
            "active_stage2_path": None,
            "board": expected_board,
            "images": [],
            "pending_trials": [],
            "errors": [f"{esp_root}: ESP directory does not exist"],
        }

    active_path = detect_active_stage2_path(chosen_dir)
    board = normalize_board_compatible(expected_board) or detect_running_board(compatible_path)

    # Resolve optional installed comparison files automatically if requested.
    if installed_uboot is None and require_installed_match and DEFAULT_INSTALLED_UBOOT.exists():
        installed_uboot = DEFAULT_INSTALLED_UBOOT
    if installed_aura is None and require_installed_match and DEFAULT_INSTALLED_AURA.exists():
        installed_aura = DEFAULT_INSTALLED_AURA

    candidates: list[str] = []
    if active_path:
        candidates.append(active_path)
    for rel in STANDARD_STAGE2_PATHS:
        if rel not in candidates:
            candidates.append(rel)

    present_paths: list[tuple[str, Path]] = []
    for rel in candidates:
        full = esp_root / rel
        if full.exists() or full.is_symlink():
            present_paths.append((rel, full))
        elif rel == active_path:
            errors.append(f"{full}: active Stage 2 path from device tree is missing on ESP")

    if not present_paths:
        errors.append(
            f"{esp_root}: no Stage 2 boot image found (checked {', '.join(candidates)})"
        )

    images: list[dict] = []
    for rel, full in present_paths:
        try:
            data = _read_regular_file(full)
            summary = inspect_stage2_bytes(data, source=str(full), owner=owner)
        except (OSError, VerificationError) as exc:
            errors.append(str(exc))
            continue
        item_errors = evaluate_summary(
            summary,
            expected_board=board,
            installed_uboot=installed_uboot,
            installed_aura=installed_aura,
            expected_uboot_commit=expected_uboot_commit,
            expected_uboot_sha256=expected_uboot_sha256,
            forbid_uboot_commits=forbid_uboot_commits,
        )
        errors.extend(item_errors)
        entry = summary.to_dict()
        entry["relative_path"] = rel
        entry["is_active"] = rel == active_path
        entry["errors"] = item_errors
        images.append(entry)

    # A strict check also authenticates every armed trial against the same trust inputs.
    pending_trials: list[dict] = []
    for rel in candidates:
        trial = esp_root / f"{rel}.next"
        if trial.exists() or trial.is_symlink():
            try:
                summary = inspect_stage2_bytes(_read_regular_file(trial), source=str(trial), owner=owner)
                entry = summary.to_dict()
                entry["relative_path"] = f"{rel}.next"
                if owner:
                    errors.extend(evaluate_summary(
                        summary, expected_board=board, expected_uboot_commit=expected_uboot_commit,
                        expected_uboot_sha256=expected_uboot_sha256,
                        forbid_uboot_commits=forbid_uboot_commits))
                    current = next((img["owner_security_version"] for img in images
                                    if img["relative_path"] == rel), None)
                    if current is None or summary.owner_security_version < current:
                        errors.append(f"{trial}: missing base image or security version downgrade")
                pending_trials.append(entry)
            except (OSError, VerificationError) as exc:
                errors.append(f"{trial}: unreadable armed trial image: {exc}")

    return {
        "ok": len(errors) == 0,
        "esp": str(esp_root),
        "active_stage2_path": active_path,
        "board": board,
        "installed_uboot": str(installed_uboot) if installed_uboot else None,
        "installed_aura": str(installed_aura) if installed_aura else None,
        "images": images,
        "pending_trials": pending_trials,
        "errors": errors,
    }


class _ConcatReader(io.RawIOBase):
    """Read-only seekable view over one or more concatenated ZIP part files."""

    def __init__(self, paths: list[Path]):
        self._handles = [p.open("rb") for p in paths]
        self._spans: list[tuple[int, int, io.BufferedReader]] = []
        offset = 0
        for handle, path in zip(self._handles, paths):
            size = path.stat().st_size
            self._spans.append((offset, offset + size, handle))
            offset += size
        self._size = offset
        self._pos = 0

    def readable(self) -> bool:
        return True

    def seekable(self) -> bool:
        return True

    def seek(self, offset: int, whence: int = io.SEEK_SET) -> int:
        if whence == io.SEEK_SET:
            target = offset
        elif whence == io.SEEK_CUR:
            target = self._pos + offset
        elif whence == io.SEEK_END:
            target = self._size + offset
        else:
            raise ValueError(f"unsupported whence {whence}")
        if target < 0:
            raise ValueError("negative seek position")
        self._pos = target
        return self._pos

    def tell(self) -> int:
        return self._pos

    def read(self, size: int = -1) -> bytes:
        if self._pos >= self._size:
            return b""
        remaining = self._size - self._pos if size is None or size < 0 else min(size, self._size - self._pos)
        chunks: list[bytes] = []
        while remaining > 0:
            found = False
            for start, end, handle in self._spans:
                if start <= self._pos < end:
                    handle.seek(self._pos - start)
                    chunk = handle.read(min(remaining, end - self._pos))
                    if not chunk:
                        return b"".join(chunks)
                    chunks.append(chunk)
                    self._pos += len(chunk)
                    remaining -= len(chunk)
                    found = True
                    break
            if not found:
                break
        return b"".join(chunks)

    def close(self) -> None:
        for handle in self._handles:
            handle.close()
        super().close()


def verify_payload_zip(
    zip_paths: list[Path],
    *,
    board: str,
    require_ctxr: bool = True,
    owner: OwnerVerification | None = None,
    installed_uboot: Path | None = None,
    installed_aura: Path | None = None,
    expected_uboot_commit: str | None = None,
    expected_uboot_sha256: str | None = None,
    forbid_uboot_commits: tuple[str, ...] = (),
) -> dict:
    """Verify boot-<board>.bin (and optionally boot-ctxr-<board>.bin) inside a payload ZIP."""
    short_board = board.strip().lower().removeprefix("apple,")
    board_compat = f"apple,{short_board}"
    wanted = [f"esp/m1n1/boot-{short_board}.bin"]
    if require_ctxr:
        wanted.append(f"esp/m1n1/boot-ctxr-{short_board}.bin")

    errors: list[str] = []
    members: list[dict] = []

    with _ConcatReader(zip_paths) as stream:
        with zipfile.ZipFile(stream, "r") as archive:
            names = archive.namelist()
            for member in wanted:
                if names.count(member) > 1:
                    errors.append(f"{member}: duplicate payload archive member")
                    continue
                if member not in names:
                    errors.append(f"{member}: missing from payload archive")
                    continue
                info = archive.getinfo(member)
                data = archive.read(info)
                try:
                    summary = inspect_stage2_bytes(data, source=member, owner=owner)
                except VerificationError as exc:
                    errors.append(str(exc))
                    continue
                item_errors = evaluate_summary(
                    summary,
                    expected_board=board_compat,
                    installed_uboot=installed_uboot,
                    installed_aura=installed_aura,
                    expected_uboot_commit=expected_uboot_commit,
                    expected_uboot_sha256=expected_uboot_sha256,
                    forbid_uboot_commits=forbid_uboot_commits,
                )
                errors.extend(item_errors)
                entry = summary.to_dict()
                entry["zip_crc32"] = f"{info.CRC:08x}"
                entry["errors"] = item_errors
                members.append(entry)

    return {
        "ok": len(errors) == 0,
        "archives": [str(p) for p in zip_paths],
        "board": board_compat,
        "members": members,
        "errors": errors,
    }


def _print_report(report: dict, as_json: bool) -> None:
    if as_json:
        print(json.dumps(report, indent=2, sort_keys=True))
        return
    status = "PASS" if report["ok"] else "FAIL"
    print(f"ESP Stage 2 verification: {status}")
    for key in ("esp", "board", "active_stage2_path", "installed_uboot", "installed_aura"):
        if report.get(key):
            print(f"  {key}: {report[key]}")
    for item in report.get("images") or report.get("members") or []:
        label = item.get("relative_path") or item["source"]
        active = " [active]" if item.get("is_active") else ""
        print(
            f"  {label}{active}: sha256={item['file_sha256'][:12]} "
            f"aura={item['aura_version'] or 'unknown'}({item['aura_sha256'][:12]}) "
            f"dtbs={item['dtb_count']} "
            f"uboot={item['uboot_commit'] or 'unknown'}({item['uboot_sha256'][:12]})"
        )
        if item.get("owner_security_version") is not None:
            print(f"    owner image and payload signatures verified, secver {item['owner_security_version']}")
        if item.get("uboot_banner"):
            print(f"    banner: {item['uboot_banner']}")
    for trial in report.get("pending_trials") or []:
        print(
            f"  trial {trial['relative_path']}: sha256={trial['file_sha256'][:12]} "
            f"uboot={trial['uboot_commit'] or 'unknown'}({trial['uboot_sha256'][:12]})"
        )
    for err in report.get("errors") or []:
        print(f"  ERROR: {err}", file=sys.stderr)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Verify actual Stage 2 / U-Boot contents on an ESP or payload archive."
    )
    sub = parser.add_subparsers(dest="command", required=True)

    def add_common_checks(sp: argparse.ArgumentParser) -> None:
        sp.add_argument("--installed-uboot", type=Path, default=None, help="Path to installed u-boot-nodtb.bin to match")
        sp.add_argument("--installed-aura", type=Path, default=None, help="Path to installed aura.bin to match")
        sp.add_argument("--expected-uboot-commit", default=None, help="Required U-Boot git commit prefix")
        sp.add_argument(
            "--expected-uboot-sha256",
            default=None,
            help="Required 64-hex SHA-256 of the decompressed U-Boot payload",
        )
        sp.add_argument(
            "--forbid-uboot-commit",
            action="append",
            default=[],
            help="Refuse a known-stale U-Boot git commit prefix (repeatable)",
        )
        sp.add_argument("--owner-public-key", type=Path,
                        help="Require both Stage 2 signatures with this trusted raw Ed25519 public key")
        sp.add_argument("--aura-dir", type=Path,
                        help="Trusted Aura code containing tools/secboot_sign.py (default /usr/share/aura)")
        sp.add_argument("--min-secver", type=int, help="Minimum owner security version (default 1)")
        sp.add_argument("--json", action="store_true", help="Emit JSON output")

    sp_esp = sub.add_parser("esp", help="Verify Stage 2 binaries on a mounted EFI system partition")
    sp_esp.add_argument("--esp", type=Path, default=DEFAULT_ESP, help="Mounted ESP root (default: /boot/efi)")
    sp_esp.add_argument("--board", default=None, help="Expected board compatible (e.g. j713 or apple,j713)")
    sp_esp.add_argument("--chosen-dir", type=Path, default=DEFAULT_CHOSEN_DIR, help=argparse.SUPPRESS)
    sp_esp.add_argument("--compatible-path", type=Path, default=DEFAULT_COMPATIBLE_PATH, help=argparse.SUPPRESS)
    sp_esp.add_argument(
        "--no-installed-match",
        action="store_true",
        help="Do not auto-compare against /usr/lib/aurora-boot/{u-boot-nodtb.bin,aura.bin}",
    )
    add_common_checks(sp_esp)

    sp_file = sub.add_parser("file", help="Verify one or more composed Stage 2 files")
    sp_file.add_argument("files", nargs="+", type=Path)
    sp_file.add_argument("--board", default=None, help="Expected board compatible (e.g. j713 or apple,j713)")
    add_common_checks(sp_file)

    sp_zip = sub.add_parser("zip", help="Verify boot-<board>.bin and boot-ctxr-<board>.bin inside a payload ZIP")
    sp_zip.add_argument("archives", nargs="+", type=Path, help="Payload ZIP or ordered .partNN files")
    sp_zip.add_argument("--board", required=True, help="Board identifier (e.g. j713 or apple,j713)")
    sp_zip.add_argument(
        "--no-require-ctxr",
        action="store_true",
        help="Only check esp/m1n1/boot-<board>.bin (do not require boot-ctxr-<board>.bin)",
    )
    add_common_checks(sp_zip)

    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    forbid = tuple(args.forbid_uboot_commit)
    owner = None
    try:
        if args.owner_public_key is not None:
            if args.installed_aura is None or args.installed_uboot is None:
                raise VerificationError("--owner-public-key requires a trusted --installed-aura template "
                                        "and an already seeded --installed-uboot")
            owner = OwnerVerification.load(
                args.aura_dir or Path("/usr/share/aura"), args.owner_public_key,
                args.installed_aura, args.installed_uboot,
                1 if args.min_secver is None else args.min_secver)
        elif args.aura_dir is not None or args.min_secver is not None:
            raise VerificationError("--aura-dir and --min-secver require --owner-public-key")
    except (OSError, VerificationError) as exc:
        _print_report({"ok": False, "errors": [str(exc)]}, args.json)
        return 1

    if args.command == "esp":
        report = verify_esp(
            args.esp,
            owner=owner,
            installed_uboot=args.installed_uboot,
            installed_aura=args.installed_aura,
            expected_board=args.board,
            expected_uboot_commit=args.expected_uboot_commit,
            expected_uboot_sha256=args.expected_uboot_sha256,
            forbid_uboot_commits=forbid,
            chosen_dir=args.chosen_dir,
            compatible_path=args.compatible_path,
            require_installed_match=not args.no_installed_match,
        )
    elif args.command == "file":
        images = []
        errors = []
        for path in args.files:
            try:
                summary = inspect_stage2_bytes(_read_regular_file(path), source=str(path), owner=owner)
            except (OSError, VerificationError) as exc:
                errors.append(str(exc))
                continue
            item_errors = evaluate_summary(
                summary,
                expected_board=args.board,
                installed_uboot=args.installed_uboot,
                installed_aura=args.installed_aura,
                expected_uboot_commit=args.expected_uboot_commit,
                expected_uboot_sha256=args.expected_uboot_sha256,
                forbid_uboot_commits=forbid,
            )
            errors.extend(item_errors)
            entry = summary.to_dict()
            entry["errors"] = item_errors
            images.append(entry)
        report = {"ok": len(errors) == 0, "board": normalize_board_compatible(args.board), "images": images, "errors": errors}
    else:
        report = verify_payload_zip(
            args.archives,
            owner=owner,
            board=args.board,
            require_ctxr=not args.no_require_ctxr,
            installed_uboot=args.installed_uboot,
            installed_aura=args.installed_aura,
            expected_uboot_commit=args.expected_uboot_commit,
            expected_uboot_sha256=args.expected_uboot_sha256,
            forbid_uboot_commits=forbid,
        )

    _print_report(report, args.json)
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
