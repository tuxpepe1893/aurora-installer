# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Synthetic GPT reference model for an offline, single-root expansion.

The test harness owns the byte store, the trusted external journal and all
payload verification. This module only models table transitions. A snapshot
checksum detects damage. It does not provide authentication or replay protection.
A conforming partition map alone cannot establish that macOS was removed.
"""
from dataclasses import dataclass
import hashlib
from pathlib import Path
import struct
import sys

_path = sys.path[:]
try:
    sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools" / "whole-disk"))
    import aurora_whole_disk as wd
finally:
    sys.path[:] = _path


_MAGIC = b"GPTsim01"
_PREFIX = struct.Struct("<8sIQ")
_COUNT = 128
_ARRAY = _COUNT * wd.ENTRY
_STATES = ("original", "prefix", "expanded")
_ROLES = {
    1: {wd.ISC}, 3: {wd.APFS}, 4: {wd.EFI}, 5: wd.BOOT_TYPES,
    6: wd.ROOT_TYPES, 7: {wd.RECOVERY},
}


def _check(ok, message):
    if not ok:
        raise ValueError(message)


def _geometry(ss, size):
    _check(type(ss) is int and ss in (512, 4096), "unsupported sector size")
    _check(type(size) is int and 3 * ss + 2 * _ARRAY < size < 1 << 63
           and size % ss == 0, "invalid disk length")


def _read(io, ss, size):
    actual = getattr(io, "size", size)
    if callable(actual):
        actual = actual()
    _check(type(actual) is int and actual == size, "disk length changed")

    def exact(offset, length):
        raw = io.read(offset, length)
        _check(isinstance(raw, (bytes, bytearray, memoryview)), "invalid GPT read")
        raw = bytes(raw)
        _check(len(raw) == length, "short GPT read")
        return raw

    length = ss + _ARRAY
    return exact(0, ss), exact(ss, length), exact(size - length, length)


def _mirror(header, ss, entries):
    raw = b"".join(entries)
    crc = wd._crc(raw)
    last = header["alt"]
    main = wd._header_bytes(header, ss, 1, last, 2, crc)
    backup = wd._header_bytes(header, ss, last, 1, last - _ARRAY // ss, crc)
    return main + raw, raw + backup


def _validate(ss, size, mbr, main, backup):
    last = size // ss - 1
    _check(mbr[446] == 0 and mbr[450] == 0xee
           and struct.unpack_from("<II", mbr, 454) == (1, min(last, 0xffffffff))
           and not any(mbr[462:510]) and mbr[510:512] == b"\x55\xaa"
           and not any(mbr[512:]), "expected a protective MBR")
    h = wd.gpt_header(main[:ss])
    _check(h and h["guid"] != wd.ZERO_GUID and h["size"] == 92 and h["n"] == _COUNT
           and main[8:12] == b"\x00\x00\x01\x00" and not any(main[20:24])
           and not any(main[92:ss]) and h["my"] == 1 and h["alt"] == last
           and h["entries"] == 2 and 2 + _ARRAY // ss <= h["first"] <= h["last"]
           < last - _ARRAY // ss, "invalid primary GPT geometry or header")
    entries = [main[i:i + wd.ENTRY] for i in range(ss, len(main), wd.ENTRY)]
    # Derive both complete copies. Exact comparison checks both array CRCs,
    # reciprocal locations, both header CRCs, disk GUID and every reserved byte.
    _check((main, backup) == _mirror(h, ss, entries), "GPT copies disagree")
    parts = {}
    ids = {h["guid"], wd.ZERO_GUID}
    # diskutil can close the slot left by macOS. Keep the actual slots and
    # GUIDs on disk. Only the in-memory role lookup uses the old numbering.
    occupied = tuple(i for i, raw in enumerate(entries, 1) if any(raw))
    _check(occupied in ((1, 3, 4, 5, 6, 7), (1, 2, 3, 4, 5, 6)),
           "unexpected occupied partition slots")
    for role, slot in zip(_ROLES, occupied):
        raw = entries[slot - 1]
        p = wd.entry_info(raw)
        _check(p["type"] in _ROLES[role] and raw[16:32] not in ids,
               f"wrong role or duplicate GUID in slot {slot}")
        ids.add(raw[16:32])
        _check(h["first"] <= p["first"] <= p["last"] <= h["last"],
               f"slot {slot} is outside usable space")
        p["start"] = p["first"] * ss
        p["end"] = (p["last"] + 1) * ss
        p["size"] = p["end"] - p["start"]
        _check(p["start"] % 4096 == p["end"] % 4096 == 0, "unaligned partition")
        parts[role] = p
    _check(parts[1]["start"] <= wd.MIB and size - parts[7]["end"] <= wd.MIB,
           "unexpected space at Apple partition boundaries")
    for i in range(3, 7):
        end = parts[i]["end"]
        _check(parts[i + 1]["start"] in (end, wd.align_up(end)),
               "partitions overlap or have an unexpected gap")
    return h, entries, parts


def _derive(ss, size, mbr, main, backup):
    h, entries, parts = _validate(ss, size, mbr, main, backup)
    moved = {"isc": parts[1], "stub": parts[3], "esp": parts[4], "boot": parts[5]}
    to, start = wd.move_targets(moved)
    _check(start <= parts[3]["start"], "moved prefix would overwrite its source")
    ops = [("move", moved[k]["uuid"], to[k]) for k in wd.MOVED]
    root = parts[6]
    targets = tuple(to[k] for k in wd.MOVED) + (start,)
    regions = tuple((parts[i]["start"], dst, parts[i]["size"])
                    for i, dst in enumerate(targets, 3))

    def apply(old, changes):
        return wd.gpt_apply(old, ss, changes, h["first"], h["last"])

    prefix = apply(entries, ops)
    expanded = apply(prefix, [("move", root["uuid"], start),
                              ("extend", root["uuid"], root["end"])])
    return Plan(ss, size, regions, mbr, ((main, backup), _mirror(h, ss, prefix),
                                         _mirror(h, ss, expanded)))


def prepare(io, sector_size, disk_bytes):
    """Validate the original mirrored tables and return immutable journal bytes."""
    _geometry(sector_size, disk_bytes)
    raw = _read(io, sector_size, disk_bytes)
    _derive(sector_size, disk_bytes, *raw)
    body = _PREFIX.pack(_MAGIC, sector_size, disk_bytes) + b"".join(raw)
    return body + hashlib.sha256(body).digest()


def restore(blob):
    """Recompute all transitions from the validated original snapshot alone."""
    _check(type(blob) is bytes and len(blob) >= _PREFIX.size, "invalid GPT snapshot")
    magic, ss, size = _PREFIX.unpack_from(blob)
    _geometry(ss, size)
    _check(magic == _MAGIC and len(blob) == _PREFIX.size + 3 * ss + 2 * _ARRAY + 32
           and hashlib.sha256(blob[:-32]).digest() == blob[-32:], "damaged GPT snapshot")
    raw = blob[_PREFIX.size:-32]
    return _derive(ss, size, raw[:ss], raw[ss:2 * ss + _ARRAY], raw[2 * ss + _ARRAY:])


def _torn(raw, old, new):
    """Exactly one incomplete contiguous write of new over old."""
    if raw == old or raw == new:
        return False
    cut = next(i for i, (a, b) in enumerate(zip(raw, new)) if a != b)
    return raw[cut:] == old[cut:]


@dataclass(frozen=True)
class Plan:
    sector_size: int
    disk_bytes: int
    regions: tuple
    _mbr: bytes
    _tables: tuple

    def _copies(self, io):
        mbr, main, backup = _read(io, self.sector_size, self.disk_bytes)
        _check(mbr == self._mbr, "protective MBR changed")
        return main, backup

    def _classify(self, copies):
        if copies in self._tables:
            i = self._tables.index(copies)
            return _STATES[i], (i,), None
        main, backup = copies
        matches = []
        for i, j in ((0, 1), (1, 0), (1, 2), (2, 1)):
            old, new = self._tables[i], self._tables[j]
            pair = (min(i, j), max(i, j))
            if main == old[0] and backup == new[1]:
                matches.append((pair, None))
            # Reversing a split pair can also start a backup write toward
            # the unchanged primary. A primary write needs a complete backup.
            if main in (old[0], new[0]) and _torn(backup, old[1], new[1]):
                matches.append((pair, (1, j)))
            if backup == new[1] and _torn(main, old[0], new[0]):
                matches.append((pair, (0, j)))
        _check(len(matches) == 1, "unrecognized or ambiguous GPT transition")
        pair, repair = matches[0]
        return _STATES[pair[1]] + "-partial", pair, repair

    def state(self, io):
        return self._classify(self._copies(io))[0]

    def switch(self, io, target):
        """Move one step after the harness has independently verified payloads."""
        _check(target in _STATES, "unknown GPT state")
        dest = _STATES.index(target)
        copies = self._copies(io)
        _, pair, repair = self._classify(copies)
        _check(dest in pair or (len(pair) == 1 and abs(pair[0] - dest) == 1),
               "nonadjacent GPT switch")

        def put(side, index):
            nonlocal copies
            data = self._tables[index][side]
            offset = self.disk_bytes - len(data) if side else self.sector_size
            _check(self._copies(io) == copies, "GPT changed before write")
            count = io.write(offset, data)
            _check(count is None or (type(count) is int and count == len(data)),
                   "short GPT write")
            io.sync()
            copies = (copies[0], data) if side else (data, copies[1])
            _check(self._copies(io) == copies, "GPT readback mismatch")

        # Complete a torn write in its existing direction before reversing.
        # A second interruption then also has at most one cut in one copy.
        if repair:
            put(*repair)
        for side in (1, 0):
            if copies[side] != self._tables[dest][side]:
                put(side, dest)
            elif side:
                # A prior run may have stopped after either write but before
                # sync. Include retries that already see two matching copies.
                io.sync()
        _check(self._copies(io) == self._tables[dest], "incomplete GPT switch")
