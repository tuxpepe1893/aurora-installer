# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Table-only tests on synthetic in-memory fixtures. No device access."""
from pathlib import Path
import struct
import sys
import unittest
import uuid
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parent))
try:
    import layout
finally:
    sys.path.pop(0)


MIB = 1 << 20
SIZE = 512 * MIB
ROLES = {
    1: (layout.wd.ISC, 1, 17),
    3: (layout.wd.APFS, 113, 145),
    4: (layout.wd.EFI, 145, 161),
    5: (layout.wd.LINUX, 161, 193),
    6: (layout.wd.LINUX, 193, 413),
    7: (layout.wd.RECOVERY, 413, 511),
}
STATES = ("original", "prefix", "expanded")
EDGES = ((0, 1), (1, 2), (2, 1), (1, 0))


def fixture(ss, state="original", mutate=None, compact=False):
    """Construct independent GPT copies, including unknown attrs on root."""
    last = SIZE // ss - 1
    mbr = bytearray(ss)
    struct.pack_into("<8sII", mbr, 446, b"\0\0\x02\0\xee\xff\xff\xff", 1, last)
    mbr[510:512] = b"\x55\xaa"
    entries = bytearray(128 * 128)
    for slot, (kind, start, end) in ROLES.items():
        if state != "original" and slot in (3, 4, 5):
            start, end = start - 96, end - 96
        if state == "expanded" and slot == 6:
            start -= 96
        index = slot - 2 if compact and slot >= 3 else slot - 1
        struct.pack_into("<16s16sQQQ72s", entries, index * 128,
                         uuid.UUID(kind).bytes_le, uuid.UUID(int=slot).bytes_le,
                         start * MIB // ss, end * MIB // ss - 1,
                         0x81000000023 if slot == 6 else 0, f"part {slot}".encode("utf-16-le"))
    if mutate:
        mutate(entries)
    tail = last - len(entries) // ss

    def header(primary):
        raw = bytearray(ss)
        struct.pack_into("<8s4I4Q16sQ3I", raw, 0, b"EFI PART", 65536, 92, 0, 0,
                         1 if primary else last, last if primary else 1, MIB // ss, tail - 1,
                         uuid.UUID(int=999).bytes_le, 2 if primary else tail,
                         128, 128, zlib.crc32(entries))
        struct.pack_into("<I", raw, 16, zlib.crc32(raw[:92]))
        return bytes(raw)

    return {0: bytes(mbr), ss: header(True) + entries, tail * ss: bytes(entries) + header(False)}


class Memory:
    size = SIZE

    def __init__(self, blocks):
        self.blocks = dict(blocks)
        self.events = []
        self.fail_at = None
        self.cut = None

    def read(self, offset, length):
        data = self.blocks[offset]
        if length != len(data):
            raise AssertionError("read outside the fixture")
        return data

    def write(self, offset, data):
        if offset == 0 or len(data) != len(self.blocks[offset]):
            raise AssertionError("write outside the GPT")
        self.events.append(offset)
        if len(self.events) == self.fail_at:
            self.blocks[offset] = data[:self.cut] + self.blocks[offset][self.cut:]
            raise InterruptedError
        self.blocks[offset] = data
        return len(data)

    def sync(self):
        self.events.append("sync")
        if len(self.events) == self.fail_at:
            raise InterruptedError


def model(ss):
    return layout.restore(layout.prepare(Memory(fixture(ss)), ss, SIZE))


class Layout(unittest.TestCase):
    def test_exact_round_trip(self):
        for ss, compact in ((512, False), (4096, False), (512, True), (4096, True)):
            disk = Memory(fixture(ss, compact=compact))
            journal = layout.prepare(disk, ss, SIZE)
            self.assertIs(type(journal), bytes)
            self.assertFalse(disk.events)
            plan = layout.restore(journal)
            self.assertEqual((plan.disk_bytes, plan.sector_size), (SIZE, ss))
            self.assertEqual(plan.regions, tuple((a * MIB, (a - 96) * MIB, (b - a) * MIB)
                                                 for _, a, b in list(ROLES.values())[1:5]))
            for state in ("prefix", "expanded", "prefix", "original"):
                plan.switch(disk, state)
                self.assertEqual(plan.state(disk), state)
                self.assertEqual(disk.blocks, fixture(ss, state, compact=compact))
                self.assertEqual(disk.events, [SIZE - ss - 16384, "sync", ss, "sync"])
                disk.events.clear()
                plan.switch(disk, state)
                self.assertEqual(disk.events, ["sync"])
                disk.events.clear()
            self.assertEqual(layout.prepare(disk, ss, SIZE), journal)

    def test_unknown_slots_and_geometry_even_with_valid_crcs(self):
        for ss in (512, 4096):
            for pos, data in [
                (128, b"x"), (7 * 128 + 48, b"x"), (5 * 128 + 16, bytes(16)),
                (4 * 128 + 16, uuid.UUID(int=3).bytes_le),
                (2 * 128, uuid.UUID(layout.wd.LINUX).bytes_le),
                (5 * 128 + 32, struct.pack("<Q", 192 * MIB // ss)),
                (5 * 128 + 32, struct.pack("<Q", 194 * MIB // ss)),
                (5 * 128 + 40, struct.pack("<Q", 413 * MIB // ss)),
                (3 * 128 + 32, struct.pack("<Q", 145 * MIB // ss + 1)),
                (40, struct.pack("<Q", 80 * MIB // ss - 1)),
            ]:
                def mutate(entries):
                    entries[pos:pos + len(data)] = data
                disk = Memory(fixture(ss, mutate=mutate))
                with self.subTest(pos=pos, ss=ss), self.assertRaises(ValueError):
                    layout.prepare(disk, ss, SIZE)
                self.assertFalse(disk.events)

    def test_corruption_and_untrusted_journal(self):
        ss = 4096
        raw = fixture(ss)
        plan = model(ss)
        blob = layout.prepare(Memory(raw), ss, SIZE)
        for bad in (b"", blob[:-1], blob + b"x", b"X" + blob[1:], bytearray(blob)):
            with self.assertRaises(ValueError):
                layout.restore(bad)
        # Recomputing the checksum cannot bless a damaged primary header.
        body = bytearray(blob[:-32])
        body[20 + ss + 16] ^= 1
        with self.assertRaises(ValueError):
            layout.restore(bytes(body) + layout.hashlib.sha256(body).digest())
        for offset in raw:
            disk = Memory(raw)
            pos = 462 if offset == 0 else 100
            data = bytearray(raw[offset])
            data[pos] ^= 1
            disk.blocks[offset] = bytes(data)
            with self.assertRaises(ValueError):
                layout.prepare(disk, ss, SIZE)
            with self.assertRaises(ValueError):
                plan.switch(disk, "prefix")
            self.assertFalse(disk.events)

    def test_wrong_size_short_io_or_unexpected_tables(self):
        ss = 512
        plan = model(ss)
        disk = Memory(fixture(ss))
        disk.size -= ss
        with self.assertRaises(ValueError):
            plan.state(disk)
        disk = Memory(fixture(ss))
        disk.read = lambda offset, length: bytes(length - 1)
        with self.assertRaises(ValueError):
            plan.state(disk)
        disk = Memory(fixture(ss))
        with self.assertRaises(ValueError):
            plan.switch(disk, "expanded")
        self.assertFalse(disk.events)
        disk.blocks[ss] = fixture(ss, "expanded")[ss]
        with self.assertRaises(ValueError):
            plan.switch(disk, "prefix")
        self.assertFalse(disk.events)
        for response in (0, None):
            disk = Memory(fixture(ss))
            disk.write = lambda offset, data: response
            with self.assertRaises(ValueError):
                plan.switch(disk, "prefix")
            self.assertEqual(disk.blocks, fixture(ss))

    def test_interruptions_at_both_flushes_and_writes(self):
        for ss in (512, 4096):
            plan = model(ss)
            for a, b in EDGES:
                src, dst = STATES[a], STATES[b]
                for stop in (1, 2, 3, 4):
                    disk = Memory(fixture(ss, src))
                    disk.fail_at = stop
                    disk.cut = 16384 + ss
                    with self.assertRaises(InterruptedError):
                        plan.switch(disk, dst)
                    state = STATES[max(a, b)] + "-partial" if stop <= 2 else dst
                    self.assertEqual(plan.state(disk), state)
                    for goal in (src, dst):
                        retry = Memory(disk.blocks)
                        plan.switch(retry, goal)
                        self.assertEqual(retry.blocks, fixture(ss, goal))

    def test_torn_writes_in_both_directions(self):
        for ss in (512, 4096):
            plan = model(ss)
            tail = SIZE - ss - 16384
            for a, b in EDGES:
                src, dst = STATES[a], STATES[b]
                old, new = fixture(ss, src), fixture(ss, dst)
                for side in (tail, ss):
                    # Every distinct mixed image that a byte-prefix write
                    # can produce has its last changed byte at one of these cuts.
                    cuts = [i + 1 for i, (x, y) in enumerate(zip(old[side], new[side])) if x != y]
                    for cut in cuts[:-1]:
                        disk = Memory(old)
                        disk.fail_at, disk.cut = (1 if side == tail else 3), cut
                        with self.assertRaises(InterruptedError):
                            plan.switch(disk, dst)
                        self.assertEqual(plan.state(disk), STATES[max(a, b)] + "-partial")
                        with self.assertRaises(ValueError):
                            plan.switch(disk, STATES[3 - a - b])
                        for goal in (src, dst):
                            retry = Memory(disk.blocks)
                            plan.switch(retry, goal)
                            self.assertEqual(retry.blocks, fixture(ss, goal))

    def test_no_other_slot_patterns_or_cross_plan_continuation(self):
        ss = 4096

        def extra(entries):
            entries[128:256] = entries[256:384]

        def misplaced(entries):
            entries[128:256] = entries[256:384]
            entries[256:384] = bytes(128)

        for mutate in (extra, misplaced):
            with self.assertRaises(ValueError):
                layout.prepare(Memory(fixture(ss, mutate=mutate)), ss, SIZE)
        for compact in (False, True):
            disk = Memory(fixture(ss, compact=compact))
            plan = layout.restore(layout.prepare(disk, ss, SIZE))
            with self.assertRaises(ValueError):
                plan.switch(Memory(fixture(ss, compact=not compact)), "prefix")
            with self.assertRaises(ValueError):
                layout.prepare(Memory(fixture(ss, "prefix", compact=compact)), ss, SIZE)

    def test_interrupted_reverse_after_one_torn_copy(self):
        for ss, compact in ((512, False), (4096, True)):
            tail = SIZE - ss - 16384
            clean = Memory(fixture(ss, compact=compact))
            plan = layout.restore(layout.prepare(clean, ss, SIZE))
            for a, b in EDGES:
                src, dst = STATES[a], STATES[b]
                initial = fixture(ss, src, compact=compact)
                for stop in (1, 3):
                    disk = Memory(initial)
                    disk.fail_at = stop
                    disk.cut = 1024 if stop == 1 else 100
                    with self.assertRaises(InterruptedError):
                        plan.switch(disk, dst)
                    self.assertEqual(plan.state(disk), STATES[max(a, b)] + "-partial")
                    reverse = Memory(disk.blocks)
                    plan.switch(reverse, src)
                    for n, event in enumerate(reverse.events, 1):
                        interrupted = Memory(disk.blocks)
                        interrupted.fail_at = n
                        interrupted.cut = 1536 if event == tail else 128
                        with self.assertRaises(InterruptedError):
                            plan.switch(interrupted, src)
                        resume = Memory(interrupted.blocks)
                        plan.switch(resume, src)
                        self.assertEqual(resume.blocks, initial)

    def test_peer_drift_during_flush_stops_before_primary_write(self):
        ss = 512
        disk = Memory(fixture(ss))
        plan = model(ss)

        def drift():
            disk.blocks[0] = b"x" + disk.blocks[0][1:]
        disk.sync = drift
        with self.assertRaises(ValueError):
            plan.switch(disk, "prefix")
        self.assertEqual(disk.events, [SIZE - ss - 16384])
        self.assertEqual(disk.blocks[ss], fixture(ss)[ss])

    def test_two_bad_copies_and_out_of_order_primary_are_refused(self):
        ss = 4096
        plan = model(ss)
        before, after = fixture(ss), fixture(ss, "prefix")
        for both in (False, True):
            disk = Memory(before)
            for off in list(before)[1:3 if both else 2]:
                cut = 1024
                disk.blocks[off] = after[off][:cut] + before[off][cut:]
            with self.assertRaises(ValueError):
                plan.switch(disk, "prefix")
            self.assertFalse(disk.events)


if __name__ == "__main__":
    unittest.main()
