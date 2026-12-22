# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Pure test model for a paired 1TR to Fedora handoff after a left shift.

The caller supplies a frozen, independently retained RootPlan. All geometry
is in bytes, with an exclusive end. UUIDs are lower-case canonical strings.
binding_sha256 identifies the original native move plan. manifest_sha256 is
the SHA-256 of the exact materialized manifest bytes. The receipt is a closed
dictionary with kind, phase, operation, plan_sha256, manifest_sha256 and
seal_sha256. Its plan digest covers the full RootPlan, including both hashes.

An independent verifier must supply VerifiedCompletion for this operation
after checking the paired 1TR seal, all destination bytes and mirrored tables,
the preserved recovery layout, freshness and the authenticated manifest.
The test represents its result, never derives it from the receipt. The seal
reference is the SHA-256 of the external seal bytes. This model performs no
signature verification.

A real implementation still needs a trusted verifier, replay-resistant
storage, owner authorization and device-locked observations before and after
each action. This model returns labels only. It never edits an ESP, authorizes
a move, selects a real disk, or creates an initramfs migration receipt.
"""
from dataclasses import asdict, dataclass
import hashlib
import json
import re
import uuid


KIND = "aurora-1tr-expansion-v1"
PHASE = "offline-complete"
MAX_BYTES = (1 << 63) - 1


def _check(ok, reason):
    if not ok:
        raise ValueError(reason)


def _size(value, sector):
    return type(value) is int and 0 < value <= MAX_BYTES and value % sector == 0


def _digest(value):
    return type(value) is str and re.fullmatch("[a-f0-9]{64}", value) is not None


def _device(value):
    return (type(value) is tuple and len(value) == 2 and
            all(type(n) is int and 0 <= n < 1 << 32 for n in value) and value[0] != 0)


@dataclass(frozen=True)
class RootPlan:
    operation: str
    disk_uuid: str
    esp_uuid: str
    root_uuid: str
    luks_uuid: str
    btrfs_uuid: str
    binding_sha256: str
    manifest_sha256: str
    header_sha256: str
    sector: int
    disk_length: int
    source: int
    destination: int
    length: int
    expanded_length: int
    offset: int

    def __post_init__(self):
        ids = (self.operation, self.disk_uuid, self.esp_uuid, self.root_uuid,
               self.luks_uuid, self.btrfs_uuid)
        for value in ids:
            _check(type(value) is str and value == str(uuid.UUID(value)) and uuid.UUID(value).int,
                   "invalid identity")
        _check(len(set(ids)) == len(ids), "duplicate identity")
        _check(all(_digest(h) for h in (self.binding_sha256, self.manifest_sha256,
                                        self.header_sha256)), "invalid digest")
        _check(type(self.sector) is int and self.sector in (512, 4096), "invalid sector")
        _check(all(_size(n, self.sector) for n in (self.disk_length, self.source, self.destination,
                                                   self.length, self.expanded_length, self.offset)),
               "out-of-range or unaligned geometry")
        _check(0 < self.source - self.destination < self.length and self.offset < self.length and
               self.destination % (1 << 20) == 0 and self.source % 4096 == self.length % 4096 == 0 and
               self.source + self.length == self.destination + self.expanded_length < self.disk_length,
               "expected an aligned overlapping left shift preserving the original end")

    def digest(self):
        """SHA-256 of sorted compact ASCII JSON, exact field names and no trailing LF."""
        encoded = json.dumps(asdict(self), sort_keys=True, separators=(",", ":")).encode("ascii")
        return hashlib.sha256(encoded).hexdigest()


@dataclass(frozen=True)
class VerifiedCompletion:
    """External verifier output, independently supplied by the synthetic harness."""

    operation: str
    plan_sha256: str
    manifest_sha256: str
    seal_sha256: str


@dataclass(frozen=True)
class Mapping:
    """Observed single dm-crypt segment with device numbers as major/minor pairs."""

    device: tuple
    backing: tuple
    offset: int
    length: int
    kind: str = "crypt"
    start: int = 0
    iv_offset: int = 0


@dataclass(frozen=True)
class HostEvidence:
    """One firmware-selected ESP and disk with one unambiguous root partition.

    The observer supplies every active segment for that root and every Btrfs
    device from the actual mount. It must reject duplicate identifiers and
    prove the final table matches the plan before reporting "expanded".
    """

    disk_uuid: str
    esp_uuid: str
    root_uuid: str
    luks_uuid: str
    btrfs_uuid: str
    header_sha256: str
    sector: int
    disk_length: int
    start: int
    length: int
    kernel_start: int
    kernel_length: int
    partition: tuple
    mappings: tuple
    filesystem_devices: tuple
    filesystem_length: int
    legacy_markers: tuple
    table_state: str
    root_format: str
    filesystem: str


def _observe(plan, host):
    _check(type(host) is HostEvidence and host.legacy_markers == (),
           "unknown host or conflicting migration markers")
    _check(host.table_state == "expanded" and host.root_format == "crypto_LUKS"
           and host.filesystem == "btrfs", "unexpected partition or filesystem state")
    for name in ("disk_uuid", "esp_uuid", "root_uuid", "luks_uuid", "btrfs_uuid", "header_sha256",
                 "sector", "disk_length"):
        value = getattr(host, name)
        expected = getattr(plan, name)
        _check(type(value) is type(expected) and value == expected, "host identity mismatch")
    for start, size in ((host.start, host.length), (host.kernel_start, host.kernel_length)):
        _check(type(start) is int and start == plan.destination and type(size) is int and
               size == plan.expanded_length, "partition geometry mismatch")
    _check(_device(host.partition) and type(host.mappings) is tuple and len(host.mappings) == 1,
           "expected one mapping")
    dm = host.mappings[0]
    _check(type(dm) is Mapping and dm.kind == "crypt" and _device(dm.device) and
           dm.device != host.partition and _device(dm.backing) and dm.backing == host.partition,
           "wrong backing device")
    _check(type(dm.start) is int and dm.start == 0 and type(dm.iv_offset) is int and
           dm.iv_offset == 0 and type(dm.offset) is int and dm.offset == plan.offset,
           "unexpected mapping offset")
    _check(type(host.filesystem_devices) is tuple and len(host.filesystem_devices) == 1 and
           _device(host.filesystem_devices[0]) and host.filesystem_devices[0] == dm.device,
           "mounted root is not the single expected mapping")
    old = plan.length - plan.offset
    new = plan.expanded_length - plan.offset
    _check(type(dm.length) is int and type(host.filesystem_length) is int and
           (dm.length, host.filesystem_length) in ((old, old), (new, old), (new, new)),
           "unexpected mapping or filesystem length")
    if dm.length == old:
        return "resize-mapping"
    if host.filesystem_length == old:
        return "resize-filesystem"
    return "complete"


def next_step(plan, receipt, host, *, verified=None, authorized=False):
    """Model one step, requiring fresh observations and external proof on every call."""
    _check(type(plan) is RootPlan and type(authorized) is bool, "invalid plan or authorization")
    _check(type(receipt) is dict and _digest(receipt.get("seal_sha256")), "missing completion seal")
    expected = {"kind": KIND, "phase": PHASE, "operation": plan.operation,
                "plan_sha256": plan.digest(), "manifest_sha256": plan.manifest_sha256,
                "seal_sha256": receipt["seal_sha256"]}
    _check(receipt == expected, "stale or conflicting receipt")
    action = _observe(plan, host)
    if verified is None:
        return "verify"
    _check(type(verified) is VerifiedCompletion and
           all(expected[k] == v for k, v in asdict(verified).items()),
           "independent completion evidence mismatch")
    if action != "complete" and not authorized:
        return "request-authorization"
    return action
