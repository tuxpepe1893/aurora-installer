# SPDX-License-Identifier: MIT
"""The ProRes initialization-row locator, on synthetic Mach-O images only.

The images are built from scratch: made-up rows, made-up addresses and a few
hand-assembled instructions. Nothing here comes from macOS.
"""
import pathlib
import struct
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from asahi_firmware import prores as P  # noqa: E402

BASE = 0xFFFFFE0007000000
TEXT = BASE + 0x4000
# With die wrappers, text starts with the device getter they call, then
# _tunableh_init (x0..x7 stored at offsets 0..56 of x8), then its callers.
GETTER = TEXT
INIT = TEXT + 4
CONST = BASE + 0x8000


def rows(count, seed):
    return [(i * 4 + 0x100, 0xFF << (i % 4 * 8), ((seed + i) % 0xFF) << (i % 4 * 8))
            for i in range(count)]


def standard(seed=1):
    # (family, number, rows, leading underscore on the table symbol)
    return [["scodec_sys", 3, rows(82, seed), True],
            ["prores", 5, rows(80, seed + 7), False],
            ["af_scodecaxi2af", 9, rows(62, seed + 13), True]]


# (family, number, soc, table index)
SELECTORS = [("scodec_sys", 3, 0x6041, 0), ("prores", 5, 0x6041, 1),
             ("af_scodecaxi2af", 9, 0x6041, 2)]


def segment(name, section, address, data, offset):
    return (struct.pack("<II16sQQQQiiII", 0x19, 152, name, address, len(data), offset,
                        len(data), 5, 5, 1, 0)
            + struct.pack("<16s16sQQIIIIIIII", section, name, address, len(data), offset,
                          0, 0, 0, 0, 0, 0, 0))


def adrp(rd, pc, target):
    pages = ((target & ~0xFFF) - (pc & ~0xFFF)) >> 12
    return 0x90000000 | (pages & 3) << 29 | ((pages >> 2) & 0x7FFFF) << 5 | rd


def tree_wrapper(pc, addresses, pivot, low, high):
    """A die wrapper: the chip ID from the context the device getter returns, a signed
    compare against `pivot` (B.LE to the `low` routes, else the `high`
    routes), a zero check of the context's next field, then the table in x2
    and a tail branch out past a pointer-authentication check. Routes are
    (chip, table index or None for a return); a chip with its low 12 bits
    clear is compared as an immediate."""
    program, labels = [], {}

    def emit(*items):
        program.extend(items)

    emit(("bl",), ("word", 0x52800009 | pivot << 5),  # BL; MOVZ w9, #pivot
         ("word", 0xF9400008),  # LDR x8, [x0]
         ("word", 0xEB09011F),  # CMP x8, x9
         ("bcond", 0xD, "low"))  # B.LE low
    for side, routes in (("high", high), ("low", low)):
        labels[side] = len(program)
        for chip, index in routes:
            if chip & 0xFFF:
                emit(("word", 0x52800009 | chip << 5), ("word", 0xEB09011F))  # MOVZ; CMP x8, x9
            else:
                emit(("word", 0xF140011F | (chip >> 12) << 10))  # CMP x8, #chip >> 12, LSL #12
            emit(("bcond", 0x0, "ret" if index is None else f"t{index}"))  # B.EQ
        emit(("b", "ret"))
    for index in sorted({i for _c, i in low + high if i is not None}):
        labels[f"t{index}"] = len(program)
        emit(("word", 0xF9400408),  # LDR x8, [x0, #8]
             ("cbnz", "ret"),  # CBNZ x8, ret
             ("adrp", index), ("add", index), ("b", "tail"))
    labels["tail"] = len(program)
    emit(("word", 0xCA1E07D0),  # EOR x16, x30, x30, LSL #1
         ("word", 0xB6F00050),  # TBZ x16, #62, +8
         ("word", 0xD4200020),  # BRK #1
         ("out",))  # B to the apply helper, outside the function
    labels["ret"] = len(program)
    emit(("word", 0xD65F0FFF))  # RETAB
    out = bytearray()
    for position, item in enumerate(program):
        here = pc + position * 4
        kind = item[0]
        if kind == "word":
            word = item[1]
        elif kind == "bl":
            word = 0x94000000 | (((GETTER - here) >> 2) & 0x3FFFFFF)
        elif kind == "out":
            word = 0x14000000 | 0x4000
        elif kind == "b":
            word = 0x14000000 | ((labels[item[1]] - position) & 0x3FFFFFF)
        elif kind == "bcond":
            word = 0x54000000 | ((labels[item[2]] - position) & 0x7FFFF) << 5 | item[1]
        elif kind == "cbnz":
            word = 0xB5000008 | ((labels[item[1]] - position) & 0x7FFFF) << 5
        elif kind == "adrp":
            word = adrp(2, here, addresses[item[1]])
        else:  # add x2, x2, #lo12
            word = 0x91000042 | (addresses[item[1]] & 0xFFF) << 10
        out += struct.pack("<I", word)
    return bytes(out)


def image(tables, selectors, origin=0, filetype=0xB, callers=(), wrappers=(), inits=(),
          extra=()):
    """`inits`: (chip, x1) for each _tunableh_init call, setting the
    context's field at offset 8 for that chip; chip None passes x0 from a
    register. `extra`: (name, build(pc)) functions placed after them."""
    const = bytearray()
    addresses = []
    for table in tables:
        addresses.append(CONST + len(const))
        const += bytes((len(table[2]) + 1) * 8)
    symbols, slots, gaps = [], bytearray(), 1
    for table in tables:
        for row in table[2]:
            # Pseudo-random gaps, so no shifted window of fig entries decodes.
            gaps = (gaps * 6364136223846793005 + 1442695040888963407) & (2**64 - 1)
            const += bytes(8 * (gaps >> 61))
            address = CONST + len(const)
            const += bytes(8)
            symbols.append(("_fig_%x_32_%x_%x_null" % row, 2, address))
            slots += struct.pack("<Q", address - BASE)
        slots += struct.pack("<Q", 0)  # the end: no fig entry at the base
    const[:len(slots)] = slots
    for table, address in zip(tables, addresses):
        prefix = "_" if table[3] else ""
        symbols.append((f"{prefix}tunableh_{table[0]}_figs_{table[1]}.figs", 2, address))
    text = bytearray()
    if wrappers:
        symbols.append(("_tunableh_chip_family_device", 1, GETTER))
        text += struct.pack("<I", 0xD65F03C0)  # RET
        symbols.append(("_tunableh_init", 1, INIT))
        for k in range(4):  # STP x(2k), x(2k+1), [x8, #16k]
            text += struct.pack("<I", 0xA9000100 | (2 * k) << 15 | (2 * k + 1) << 10 | 2 * k)
        text += struct.pack("<I", 0xD65F03C0)
        for index, (chip, field) in enumerate(inits):
            pc = TEXT + len(text)
            symbols.append((f"_set_tunables_{index}", 1, pc))
            text += struct.pack("<IIII",
                                0xAA1303E0 if chip is None  # MOV x0, x19
                                else 0x52800000 | chip << 5,  # MOVZ w0, #chip
                                0xD2800001 | field << 5,  # MOVZ x1, #field
                                0x94000000 | ((INIT - pc - 8) >> 2) & 0x3FFFFFF,  # BL init
                                0xD65F03C0)
        for name, build in extra:
            symbols.append((name, 1, TEXT + len(text)))
            text += build(TEXT + len(text))
    selector_addrs = []
    for sel in selectors:
        pc = TEXT + len(text)
        selector_addrs.append(pc)
        if len(sel) == 4:
            family, number, soc, index = sel
            symbols.append((f"_tunableh_{family}_figs_{number}_apply_to", 1, pc))
            target = addresses[index]
            pages = ((target & ~0xFFF) - ((pc + 4) & ~0xFFF)) >> 12
            text += struct.pack("<IIII", 0x52800000 | (soc & 0xFFFF) << 5,
                                0x90000008 | (pages & 3) << 29 | ((pages >> 2) & 0x7FFFF) << 5,
                                0x91000108 | (target & 0xFFF) << 10, 0xD65F03C0)
        else:
            # Multi-chip selector: (family, number, soc_a, idx_a, soc_b, idx_b)
            # Branches on CMP w8, w9 / B.EQ / B.NE and returns with RETABSPPC.
            family, number, soc_a, idx_a, soc_b, idx_b = sel
            symbols.append((f"_tunableh_{family}_figs_{number}_apply_to", 1, pc))
            tgt_a, tgt_b = addresses[idx_a], addresses[idx_b]
            pages_b = ((tgt_b & ~0xFFF) - ((pc + 24) & ~0xFFF)) >> 12
            pages_a = ((tgt_a & ~0xFFF) - ((pc + 40) & ~0xFFF)) >> 12
            text += struct.pack(
                "<IIIIIIIIIIIII",
                0x52800009 | (soc_a & 0xFFFF) << 5,  # +0:  MOVZ w9, #soc_a
                0x6B09011F,                           # +4:  CMP w8, w9
                0x54000100,                           # +8:  B.EQ +40 (+32 bytes)
                0x52800009 | (soc_b & 0xFFFF) << 5,  # +12: MOVZ w9, #soc_b
                0x6B09011F,                           # +16: CMP w8, w9
                0x54000081,                           # +20: B.NE +36 (+16 bytes)
                0x90000008 | (pages_b & 3) << 29 | ((pages_b >> 2) & 0x7FFFF) << 5,
                0x91000108 | (tgt_b & 0xFFF) << 10,
                0xD65F03C0,                           # +32: RET
                0x5520001F,                           # +36: RETABSPPC #0
                0x90000008 | (pages_a & 3) << 29 | ((pages_a >> 2) & 0x7FFFF) << 5,
                0x91000108 | (tgt_a & 0xFFF) << 10,
                0xD65F03C0,                           # +48: RET
            )
    for caller_name, sel_idx in callers:
        pc = TEXT + len(text)
        symbols.append((caller_name, 1, pc))
        delta = (selector_addrs[sel_idx] - pc) >> 2
        text += struct.pack("<I", 0x14000000 | (delta & 0x3FFFFFF))
    for wrapper_name, build in wrappers:
        pc = TEXT + len(text)
        symbols.append((wrapper_name, 1, pc))
        text += build(pc, addresses)
    if not text:
        text += struct.pack("<I", 0xD65F03C0)
    strings, nlist = bytearray(b"\0"), bytearray()
    for name, section, value in symbols:
        nlist += struct.pack("<IBBHQ", len(strings), 0x0E, section, 0, value)
        strings += name.encode() + b"\0"
    symoff = origin + 0x2000 + ((len(const) + 0xFFF) & ~0xFFF)
    commands = (segment(b"__TEXT_EXEC", b"__text", TEXT, text, origin + 0x1000)
                + segment(b"__DATA_CONST", b"__const", CONST, const, origin + 0x2000)
                + struct.pack("<IIIIII", 2, 24, symoff, len(symbols), symoff + len(nlist),
                              len(strings)))
    out = bytearray(struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, filetype, 3,
                                len(commands), 0, 0) + commands)
    out += bytes(0x1000 - len(out)) + text
    out += bytes(0x2000 - len(out)) + const
    out += bytes(symoff - origin - len(out)) + nlist + strings
    return bytes(out)


def collection(entry, name="com.apple.driver.AppleProResHW"):
    identifier = name.encode() + b"\0"
    size = (32 + len(identifier) + 7) & ~7
    command = struct.pack("<IIQQII", 0x80000035, size, BASE, 0x4000, 32, 0) + identifier
    command += bytes(size - len(command))
    out = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 0xC, 1, len(command), 0, 0)
    out += command
    return out + bytes(0x4000 - len(out)) + entry


def expected(tables):
    out = bytearray(struct.pack("<4sIII", b"APRI", 1, 0x6041, 3))
    for index, table in enumerate(tables):
        out += struct.pack("<II", index + 1, len(table[2]))
        for row in table[2]:
            out += struct.pack("<III", *row)
    return bytes(out)


class ProResTest(unittest.TestCase):
    def test_thin_image(self):
        tables = standard()
        blob = P.extract(image(tables, SELECTORS))
        self.assertEqual(blob, expected(tables))
        self.assertEqual(len(blob), 2728)

    def test_kernel_collection_entry(self):
        tables = standard(40)
        self.assertEqual(P.extract(collection(image(tables, SELECTORS, origin=0x4000))),
                         expected(tables))

    def test_collection_without_the_kext(self):
        entry = image(standard(), SELECTORS, origin=0x4000)
        self.assertIsNone(P.extract(collection(entry, "com.apple.driver.Other")))

    def test_no_t6041_selector(self):
        selectors = [(f, n, 0x8140, i) for f, n, _s, i in SELECTORS]
        self.assertIsNone(P.extract(image(standard(), selectors)))

    def test_other_selectors_are_ignored(self):
        others = standard(90)
        for table in others:
            table[1] += 20
        selectors = SELECTORS + [(t[0], 30, 0x8112, i + 3) for i, t in enumerate(others)]
        tables = standard() + others
        self.assertEqual(P.extract(image(tables, selectors)), expected(tables[:3]))

    def test_damaged_table(self):
        tables = standard()
        offset, mask, _value = tables[1][2][10]
        tables[1][2][10] = (offset, mask, ~mask & 0xFFFFFFFF)
        with self.assertRaisesRegex(P.ProResError, "ProRes core: .* found 0"):
            P.extract(image(tables, SELECTORS))

    def test_wrong_count(self):
        tables = standard()
        tables[2][2].pop()
        with self.assertRaisesRegex(P.ProResError, "SCODEC wrapper: .* found 0"):
            P.extract(image(tables, SELECTORS))

    def test_duplicate_offset(self):
        tables = standard()
        tables[0][2][5] = (tables[0][2][4][0],) + tables[0][2][5][1:]
        with self.assertRaises(P.ProResError):
            P.extract(image(tables, SELECTORS))

    def test_two_t6041_tables(self):
        tables = standard() + [["prores", 6, rows(80, 77), True]]
        with self.assertRaisesRegex(P.ProResError, "ProRes core: .* found 2"):
            P.extract(image(tables, SELECTORS + [("prores", 6, 0x6041, 3)]))

    def test_missing_family(self):
        with self.assertRaises(P.ProResError):
            P.extract(image(standard(), SELECTORS[:2]))

    def test_truncated_input(self):
        with self.assertRaises(P.ProResError):
            P.extract(image(standard(), SELECTORS)[:0x1800])
        with self.assertRaises(P.ProResError):
            P.extract(b"\1\2\3")

    def test_section_past_the_address_space(self):
        # The native reader has the same two cases
        # (ProResInitFirmwareTests.swift): a function that runs to the end of
        # a section which wraps is no selector, and code further into a
        # section than any file offset is not read.
        address = 32 + 72 + 32  # the __text section header: address, then size
        data = bytearray(image(standard(), [("prores", 5, 0x6041, 1)]))
        struct.pack_into("<Q", data, address + 8, 2**64 - 1 - 0x1000)
        self.assertIsNone(P.extract(bytes(data)))
        data = bytearray(image(standard(), SELECTORS))
        struct.pack_into("<QQ", data, address, 0, 2**64 - 1)
        self.assertIsNone(P.extract(bytes(data)))

    def test_failures_carry_no_row_data(self):
        tables = standard()
        tables[0][2][0] = (0x100, 0xFF, 0x12345678)
        with self.assertRaises(P.ProResError) as caught:
            P.extract(image(tables, SELECTORS))
        self.assertNotIn("12345678", str(caught.exception))

    def test_chips(self):
        self.assertEqual(P.CHIPS, {0x6031, 0x6032, 0x6040, 0x6041, 0x6050, 0x8132, 0x8142,
                                   0x8152})
        self.assertEqual(P.name_for(0x6031), "apple/prores-t6031-init.bin")
        self.assertEqual(P.name_for(0x6032), "apple/prores-t6031-init.bin")
        self.assertEqual(P.name_for(0x6040), "apple/prores-t6041-init.bin")
        self.assertEqual(set(P.STANDALONE_PROFILES), {0x6031, 0x6032, 0x6041, 0x6050})
        self.assertEqual(P.name_for(0x6031, standalone=True),
                         "apple/prores-t6031-standalone-init.bin")
        self.assertEqual(P.name_for(0x6032, standalone=True),
                         "apple/prores-t6031-standalone-init.bin")
        self.assertEqual(P.name_for(0x6041, standalone=True),
                         "apple/prores-t6041-standalone-init.bin")
        self.assertEqual(P.name_for(0x6050, standalone=True),
                         "apple/prores-t6050-standalone-init.bin")
        self.assertIsNone(P.name_for(0x6040, standalone=True))
        self.assertEqual(P.name_for(0x6041), "apple/prores-t6041-init.bin")
        self.assertEqual(P.name_for(0x6050), "apple/prores-t6050-init.bin")
        self.assertEqual(P.name_for(0x8132), "apple/prores-t8132-init.bin")
        self.assertEqual(P.name_for(0x8142), "apple/prores-t8142-init.bin")
        self.assertEqual(P.name_for(0x8152), "apple/prores-t8152-init.bin")
        self.assertIsNone(P.name_for(0x6000))
        for chip in (0x6000, 0x6020, 0x6030, 0x8103, 0x8140):
            self.assertNotIn(chip, P.CHIPS)

    def test_t8132_thin_and_collection(self):
        tables = [["scodec_sys", 4, rows(82, 3), True],
                  ["prores", 6, rows(80, 11), False],
                  ["af_scodecaxi2af", 10, rows(48, 19), True]]
        selectors = [("scodec_sys", 4, 0x8132, 0),
                     ("prores", 6, 0x8132, 1),
                     ("af_scodecaxi2af", 10, 0x8132, 2)]
        raw = image(tables, selectors)
        blob = P.extract(raw, chip=0x8132)
        exp = bytearray(struct.pack("<4sIII", b"APRI", 1, 0x8132, 3))
        for idx, tbl in enumerate(tables):
            exp += struct.pack("<II", idx + 1, len(tbl[2]))
            for row in tbl[2]:
                exp += struct.pack("<III", *row)
        self.assertEqual(blob, bytes(exp))
        self.assertEqual(len(blob), 2560)
        self.assertEqual(P.extract(collection(raw), chip=0x8132), bytes(exp))
        self.assertIsNone(P.extract(raw, chip=0x6041))

    def test_t8152_thin_and_collection(self):
        # Multi-chip selectors (0x8152 + 0x8142) plus distractor ced/ssw
        # callers to exercise branch isolation and SCODEC caller scoping.
        sc_8152 = rows(82, 5)
        sc_8142 = rows(82, 41)
        pr_8152 = rows(80, 13)
        pr_8142 = rows(80, 53)
        ced_8152 = rows(11, 21)
        ced_8142 = rows(11, 61)
        ced_val = rows(11, 71)
        ssw_8152 = [(0x0, 0xFF, 0x42)]
        ssw_other = [(0x4, 0xFF, 0x24)]
        tables = [
            ["scodec_sys", 32, sc_8152, True],
            ["scodec_sys", 31, sc_8142, True],
            ["prores", 54, pr_8152, False],
            ["prores", 53, pr_8142, True],
            ["ced", 273, ced_8152, True],
            ["ced", 271, ced_8142, True],
            ["ced", 272, ced_val, True],
            ["ssw", 1, ssw_8152, True],
            ["ssw", 2, ssw_other, True],
        ]
        selectors = [
            ("scodec_sys", 37, 0x8152, 0, 0x8142, 1),
            ("prores", 59, 0x8152, 2, 0x8142, 3),
            ("ced", 283, 0x8152, 4, 0x8142, 5),
            ("ced", 282, 0x8152, 6, 0x8142, 5),
            ("ssw", 5, 0x8152, 7, 0x8142, 7),
            ("ssw", 18, 0x8152, 8),
        ]
        callers = [
            ("_tunableh_die_0_soc_subsystem2_scodec_scodec_ced_default_apply_to", 2),
            ("_tunableh_die_0_soc_subsystem2_scodec_scodec_ced_cllt_validation_apply_to", 3),
            ("_tunableh_die_0_soc_subsystem2_scodec_scodec_sys_ssw_default_apply_to", 4),
            ("_tunableh_die_0_soc_subsystem1_display_ext0_ssw_default_apply_to", 5),
        ]
        raw = image(tables, selectors, callers=callers)
        blob = P.extract(raw, chip=0x8152)
        ctrl = ced_8152 + [(o + 0x1000, m, v) for o, m, v in ssw_8152]
        exp = bytearray(struct.pack("<4sIII", b"APRI", 1, 0x8152, 4))
        for bid, blk in ((1, sc_8152), (2, pr_8152), (3, ()), (4, ctrl)):
            exp += struct.pack("<II", bid, len(blk))
            for row in blk:
                exp += struct.pack("<III", *row)
        self.assertEqual(blob, bytes(exp))
        self.assertEqual(len(blob), 2136)
        self.assertEqual(P.extract(collection(raw), chip=0x8152), bytes(exp))
        self.assertIsNone(P.extract(raw, chip=0x6041))

    @staticmethod
    def apri(soc, blocks):
        out = bytearray(struct.pack("<4sIII", b"APRI", 1, soc, len(blocks)))
        for bid, blk in enumerate(blocks, 1):
            out += struct.pack("<II", bid, len(blk))
            for row in blk:
                out += struct.pack("<III", *row)
        return bytes(out)

    def t6050_image(self, callers=True):
        # Two engines take core rows for 0x6050: the SCODEC ProRes engine
        # (table 1) and a second engine (table 2). Only the first is ours.
        tables = [["scodec_sys", 40, rows(82, 7), True],
                  ["prores", 53, rows(80, 17), True],
                  ["prores", 88, rows(80, 29), True],
                  ["af_scodecaxi2af", 41, rows(62, 37), True],
                  ["ced", 271, rows(11, 43), True],
                  ["ssw", 1, [(0x0, 0xFF, 0x11)], True]]
        selectors = [("scodec_sys", 50, 0x6050, 0),
                     ("prores", 79, 0x6050, 1),
                     ("prores", 93, 0x6050, 2),
                     ("af_scodecaxi2af", 51, 0x6050, 3),
                     ("ced", 283, 0x6050, 4),
                     ("ssw", 5, 0x6050, 5)]
        wrappers = [
            ("_tunableh_die_0_soc_subsystem3_s_codec_prores0_default_apply_to", 1),
            ("_tunableh_die_0_soc_subsystem4_other_prores_default_apply_to", 2),
            ("_tunableh_die_0_soc_subsystem3_scodec_scodec_ced_default_apply_to", 4),
            ("_tunableh_die_0_soc_subsystem3_scodec_scodec_sys_ssw_default_apply_to", 5),
        ]
        if not callers:
            wrappers = [w for w in wrappers if "prores0" not in w[0]]
        return tables, image(tables, selectors, callers=wrappers)

    def test_t6050_core_from_the_codec_engine(self):
        tables, raw = self.t6050_image()
        ctrl = tables[4][2] + [(o + 0x1000, m, v) for o, m, v in tables[5][2]]
        exp = self.apri(0x6050, [tables[0][2], tables[1][2], tables[3][2], ctrl])
        self.assertEqual(P.extract(raw, chip=0x6050), exp)
        self.assertEqual(len(exp), 2880)
        self.assertEqual(P.extract(collection(raw), chip=0x6050), exp)
        self.assertIsNone(P.extract(raw, chip=0x6041))

    def test_t6050_core_needs_the_codec_engine_wrapper(self):
        _tables, raw = self.t6050_image(callers=False)
        with self.assertRaisesRegex(P.ProResError, "1 T6050 block"):
            P.extract(raw, chip=0x6050)

    def test_t8142_thin_and_collection(self):
        # T8142 shares a CED selector with T8152 and has its own 38-row wrapper.
        tables = [["scodec_sys", 31, rows(82, 41), True],
                  ["prores", 53, rows(80, 53), True],
                  ["af_scodecaxi2af", 12, rows(38, 59), True],
                  ["ced", 271, rows(11, 61), True],
                  ["ced", 273, rows(11, 21), True],
                  ["ssw", 1, [(0x0, 0xFF, 0x42)], True]]
        selectors = [("scodec_sys", 37, 0x8142, 0),
                     ("prores", 59, 0x8142, 1),
                     ("af_scodecaxi2af", 14, 0x8142, 2),
                     ("ced", 283, 0x8152, 4, 0x8142, 3),
                     ("ssw", 5, 0x8152, 5, 0x8142, 5)]
        callers = [
            ("_tunableh_die_0_soc_subsystem2_scodec_scodec_ced_default_apply_to", 3),
            ("_tunableh_die_0_soc_subsystem2_scodec_scodec_sys_ssw_default_apply_to", 4),
        ]
        raw = image(tables, selectors, callers=callers)
        ctrl = tables[3][2] + [(0x1000, 0xFF, 0x42)]
        exp = self.apri(0x8142, [tables[0][2], tables[1][2], tables[2][2], ctrl])
        self.assertEqual(P.extract(raw, chip=0x8142), exp)
        self.assertEqual(len(exp), 2592)
        self.assertEqual(P.extract(collection(raw), chip=0x8142), exp)
        self.assertIsNone(P.extract(raw, chip=0x6050))

    T6031_SUFFIXES = ("_s_codec_scodec_sys_default_apply_to",
                      "_s_codec_prores0_default_apply_to",
                      "_s_codec_af_scodecaxi2af_top_af_scodecaxi2af_default_apply_to")

    def t6031_image(self, die1_high=None, die1_low=None, inits=((0x6031, 0), (0x6032, 0)),
                    extra=()):
        """Per family a table for T6031/T6032 and one for a lower chip, chosen
        by die wrappers only (the selectors are for another chip). The die 0
        wrapper sends both chips to the first table; die 1 (T6032 only) can
        be given other routes."""
        tables = [["scodec_sys", 2, rows(52, 3), True],
                  ["scodec_sys", 7, rows(52, 31), True],
                  ["prores", 1, rows(65, 5), True],
                  ["prores", 4, rows(65, 37), False],
                  ["af_scodecaxi2af", 2, rows(57, 11), True],
                  ["af_scodecaxi2af", 12, rows(57, 41), True]]
        # Selectors for another chip, as every AppleProResHW image has them;
        # they reach both tables of each family and must play no part.
        selectors = [("scodec_sys", 9, 0x8132, 0, 0x8112, 1),
                     ("prores", 9, 0x8132, 2, 0x8112, 3),
                     ("af_scodecaxi2af", 9, 0x8132, 4, 0x8112, 5)]
        wrappers = []
        for family, suffix in enumerate(self.T6031_SUFFIXES):
            mine, other = family * 2, family * 2 + 1
            high = [(0x6031, mine), (0x6032, mine)]
            low = [(0x6000, other), (0x6011, other), (0x6020, other)]
            wrappers.append((f"_tunableh_die_0_afnc_subsystem1{suffix}",
                             lambda pc, a, h=high, lo=low: tree_wrapper(pc, a, 0x6020, lo, h)))
            h1 = high[1:] if die1_high is None else die1_high(mine, other)
            l1 = low if die1_low is None else die1_low(mine, other)
            wrappers.append((f"_tunableh_die_1_afnc_subsystem1{suffix}",
                             lambda pc, a, h=h1, lo=l1: tree_wrapper(pc, a, 0x6020, lo, h)))
            # Another engine's wrapper: same family, other suffix, other table.
            wrappers.append((f"_tunableh_die_0_afnc_subsystem0_sprotop_{tables[mine][0]}"
                             "_default_apply_to",
                             lambda pc, a, o=other: tree_wrapper(pc, a, 0x6020, [], [(0x6031, o)])))
        return tables, image(tables, selectors, wrappers=wrappers, inits=inits, extra=extra)

    @staticmethod
    def functions(raw, prefix):
        """(code, address) of every function whose name starts with `prefix`,
        with the image's table addresses by name."""
        image_ = P._appleproreshw(raw)
        found = []
        for name, value, section in image_.symbols:
            if name.startswith(prefix):
                size = image_.end(value, section) - value
                start = image_.file_offset(value, size)
                found.append((raw[start:start + size], value))
        tables = {name: value for name, value, _s in image_.symbols if name.endswith(".figs")}
        return found, tables, image_

    def test_t6031_signed_compare_tree(self):
        tables, raw = self.t6031_image(inits=((0x6031, 0), (0x6032, 0), (0x6000, 0)))
        # Both sides of the signed pivot resolve exactly, including the
        # immediate compare the eq/ne walk cannot follow.
        found, addresses, image_ = self.functions(
            raw, "_tunableh_die_0_afnc_subsystem1_s_codec_scodec_sys")
        code, address = found[0]
        self.assertEqual(P._evaluate(code, address, 0x6031, P._context(image_, 0x6031)),
                         addresses["_tunableh_scodec_sys_figs_2.figs"])
        self.assertEqual(P._evaluate(code, address, 0x6000, P._context(image_, 0x6000)),
                         addresses["_tunableh_scodec_sys_figs_7.figs"])
        exp = self.apri(0x6031, [tables[0][2], tables[2][2], tables[4][2]])
        self.assertEqual(P.extract(raw, chip=0x6031), exp)
        self.assertEqual(len(exp), 2128)
        self.assertEqual(P.extract(raw, chip=0x6032), exp)
        self.assertEqual(P.extract(collection(raw), chip=0x6031), exp)
        self.assertEqual(P.extract(collection(raw), chip=0x6032), exp)
        self.assertEqual(P.name_for(0x6032), "apple/prores-t6031-init.bin")
        self.assertIsNone(P.extract(raw, chip=0x6041))

    def test_t6041_standalone_engine(self):
        # T6041 apr1: an empty system block, the core rows and its own
        # af_proresaxi2af wrapper, from the family selectors for T6041.
        tables = standard() + [["af_proresaxi2af", 52, rows(47, 23), True],
                               ["af_proresaxi2af", 20, rows(47, 61), True]]
        selectors = SELECTORS + [("af_proresaxi2af", 58, 0x6041, 3, 0x8140, 4)]
        raw = image(tables, selectors)
        exp = self.apri(0x6041, [[], tables[1][2], tables[3][2]])
        self.assertEqual(len(exp), 1564)
        self.assertEqual(P.extract(raw, chip=0x6041, standalone=True), exp)
        self.assertEqual(P.extract(collection(raw), chip=0x6041, standalone=True), exp)
        # The SCODEC engine's container is unchanged.
        self.assertEqual(P.extract(raw, chip=0x6041), expected(tables[:3]))
        # T6040 has no such engine.
        self.assertIsNone(P.extract(raw, chip=0x6040, standalone=True))
        # Without the wrapper selector the block is missing.
        with self.assertRaisesRegex(P.ProResError, "1 T6041 block"):
            P.extract(image(tables, SELECTORS), chip=0x6041, standalone=True)
        # A wrapper table of another length is not taken.
        tables[3][2].pop()
        with self.assertRaisesRegex(P.ProResError, "ProRes wrapper: .* found 0"):
            P.extract(image(tables, selectors), chip=0x6041, standalone=True)

    def test_t6050_standalone_engine(self):
        # T6050 apr1 has core rows of its own, and its wrapper has a second
        # table that only turns on parity checks. The engine's default
        # wrappers pick the two tables; each die has its own selectors.
        tables = [["prores", 53, rows(80, 17), True],
                  ["prores", 88, rows(80, 29), True],
                  ["af_proresaxi2af", 77, rows(47, 23), True],
                  ["af_proresaxi2af", 78, rows(2, 61), True]]
        selectors = [("prores", 79, 0x6050, 0),
                     ("prores", 93, 0x6050, 1),
                     ("prores", 104, 0x6050, 1),
                     ("af_proresaxi2af", 87, 0x6050, 2),
                     ("af_proresaxi2af", 95, 0x6050, 2),
                     ("af_proresaxi2af", 88, 0x6050, 3)]
        gfx = "_tunableh_%s_gfx_die_soc_subsystem1_sprotop_prores"
        callers = [
            ("_tunableh_primary_cpu_die_soc_subsystem7_s_codec_prores0_default_apply_to", 0),
            (gfx % "primary" + "_default_apply_to", 1),
            (gfx % "secondary" + "_default_apply_to", 2),
            (gfx % "primary" + "_axi2af_af_proresaxi2af_default_apply_to", 3),
            (gfx % "secondary" + "_axi2af_af_proresaxi2af_default_apply_to", 4),
            (gfx % "primary" + "_axi2af_af_proresaxi2af_parity_check_enable_apply_to", 5),
        ]
        raw = image(tables, selectors, callers=callers)
        exp = self.apri(0x6050, [[], tables[1][2], tables[2][2]])
        self.assertEqual(len(exp), 1564)
        self.assertEqual(P.extract(raw, chip=0x6050, standalone=True), exp)
        self.assertEqual(P.extract(collection(raw), chip=0x6050, standalone=True), exp)
        self.assertIsNone(P.extract(raw, chip=0x6041, standalone=True))
        # The SCODEC engine's core rows are never taken for this engine.
        with self.assertRaisesRegex(P.ProResError, "1 T6050 block"):
            P.extract(image(tables, selectors, callers=[callers[0]] + callers[3:]),
                      chip=0x6050, standalone=True)
        # Dies that pick different core tables are refused.
        selectors[2] = ("prores", 104, 0x6050, 0)
        with self.assertRaisesRegex(P.ProResError, "ProRes core: .* found 2"):
            P.extract(image(tables, selectors, callers=callers), chip=0x6050, standalone=True)

    def test_t6031_standalone_engine(self):
        # T6031/T6032 apr1: the standalone engine's own die wrappers choose
        # the core and wrapper tables; the SCODEC engine's wrappers and the
        # selectors for another chip play no part.
        tables = [["prores", 1, rows(65, 5), True],
                  ["prores", 4, rows(65, 37), False],
                  ["af_proresaxi2af", 1, rows(35, 11), True],
                  ["af_proresaxi2af", 10, rows(35, 41), True]]
        selectors = [("prores", 9, 0x8132, 1, 0x8112, 0),
                     ("af_proresaxi2af", 9, 0x8132, 3, 0x8112, 2)]
        wrappers = []
        for mine, other, suffix in (
                (0, 1, "_sprotop_prores_default_apply_to"),
                (2, 3, "_sprotop_prores_axi2af_af_proresaxi2af_default_apply_to")):
            high = [(0x6031, mine), (0x6032, mine)]
            low = [(0x6000, other), (0x6020, other)]
            wrappers.append((f"_tunableh_die_0_afnc_subsystem0{suffix}",
                             lambda pc, a, h=high, lo=low: tree_wrapper(pc, a, 0x6020, lo, h)))
            wrappers.append((f"_tunableh_die_1_afnc_subsystem0{suffix}",
                             lambda pc, a, h=high[1:], lo=low:
                             tree_wrapper(pc, a, 0x6020, lo, h)))
        # The SCODEC engine's core wrapper sends T6031 to the other table.
        wrappers.append(("_tunableh_die_0_afnc_subsystem1_s_codec_prores0_default_apply_to",
                         lambda pc, a: tree_wrapper(pc, a, 0x6020, [], [(0x6031, 1)])))
        raw = image(tables, selectors, wrappers=wrappers,
                    inits=((0x6031, 0), (0x6032, 0)))
        exp = self.apri(0x6031, [[], tables[0][2], tables[2][2]])
        self.assertEqual(len(exp), 1240)
        self.assertEqual(P.extract(raw, chip=0x6031, standalone=True), exp)
        self.assertEqual(P.extract(raw, chip=0x6032, standalone=True), exp)
        self.assertEqual(P.extract(collection(raw), chip=0x6032, standalone=True), exp)
        self.assertIsNone(P.extract(raw, chip=0x6041, standalone=True))
        self.assertIsNone(P.extract(raw, chip=0x6030, standalone=True))

    def test_t6031_chip_falling_through_to_ret(self):
        # T6032 in the tree but routed to the return: no table, no file.
        def ret(_mine, _other):
            return [(0x6032, None)]
        _tables, raw = self.t6031_image(die1_high=ret)
        found, _addresses, image_ = self.functions(raw, "_tunableh_die_1_")
        self.assertEqual(len(found), 3)
        for code, address in found:
            self.assertIsNone(P._evaluate(code, address, 0x6032, P._context(image_, 0x6032)))
            self.assertIsNone(P._evaluate(code, address, 0x6033, P._context(image_, 0x6033)))
        # Die 0 still applies to T6032 and picks its table.
        self.assertIsNotNone(P.extract(raw, chip=0x6032))

        tables = [["scodec_sys", 2, rows(52, 3), True], ["prores", 1, rows(65, 5), True]]
        wrappers = [(f"_tunableh_die_0_afnc_subsystem1{suffix}",
                     lambda pc, a: tree_wrapper(pc, a, 0x6020, [], [(0x6032, None)]))
                    for suffix in self.T6031_SUFFIXES]
        raw = image(tables, [("prores", 9, 0x8132, 1)], wrappers=wrappers)
        self.assertIsNone(P.extract(raw, chip=0x6032))
        self.assertIsNone(P.extract(raw, chip=0x6031))

    def test_t6031_die_wrappers_disagree(self):
        def other(_mine, other_):
            return [(0x6032, other_)]
        _tables, raw = self.t6031_image(die1_high=other)
        with self.assertRaisesRegex(P.ProResError, "SCODEC-system: T6031 die wrappers disagree"):
            P.extract(raw, chip=0x6032)
        # T6031 has no die 1 route, so only die 0 applies.
        self.assertIsNotNone(P.extract(raw, chip=0x6031))

    def test_t6031_missing_family_wrapper(self):
        tables, _raw = self.t6031_image()
        tables = tables[:4]
        wrappers = [(f"_tunableh_die_0_afnc_subsystem1{suffix}",
                     lambda pc, a: tree_wrapper(pc, a, 0x6020, [], [(0x6031, 0)]))
                    for suffix in self.T6031_SUFFIXES[:1]]
        raw = image(tables, [("prores", 9, 0x8132, 2)], wrappers=wrappers, inits=[(0x6031, 0)])
        with self.assertRaisesRegex(P.ProResError, "2 T6031 block"):
            P.extract(raw, chip=0x6031)

    def test_t6031_unresolved_wrapper(self):
        # A compare on a register the wrapper never loaded cannot be resolved.
        tables = [["prores", 1, rows(65, 5), True]]

        def build(pc, addresses):
            code = bytearray(tree_wrapper(pc, addresses, 0x6020, [], [(0x6031, 0)]))
            struct.pack_into("<I", code, 12, 0xEB0A011F)  # CMP x8, x10
            return bytes(code)
        raw = image(tables, [("prores", 9, 0x8132, 0)],
                    wrappers=[("_tunableh_die_0_x" + self.T6031_SUFFIXES[1], build)])
        with self.assertRaisesRegex(P.ProResError, "unresolved die wrapper"):
            P.extract(raw, chip=0x6031)

    def test_t6031_context_field_needs_proof(self):
        # The wrappers branch on the context's field at offset 8. Without
        # _tunableh_init calls for the chip, or with calls that disagree, its
        # value is unknown: unresolved, never taken as 0.
        for inits in ((), ((0x6040, 0),), ((0x6031, 0), (0x6031, 1))):
            _tables, raw = self.t6031_image(inits=inits)
            with self.assertRaisesRegex(P.ProResError, "unresolved die wrapper"):
                P.extract(raw, chip=0x6031)
        # Proven non-zero: every wrapper returns without a table.
        _tables, raw = self.t6031_image(inits=((0x6031, 1), (0x6032, 1)))
        self.assertIsNone(P.extract(raw, chip=0x6031))
        # An init that does more than store its arguments proves nothing.
        _tables, raw = self.t6031_image()
        image_ = P._appleproreshw(raw)
        self.assertEqual(P._context(image_, 0x6031)[0][8], 0)
        patched = bytearray(raw)
        start = image_.file_offset(INIT, 4)
        struct.pack_into("<I", patched, start + 16, 0xF9000509)  # STR x9, [x8, #8]
        self.assertNotIn(8, P._context(P._appleproreshw(bytes(patched)), 0x6031)[0])
        with self.assertRaisesRegex(P.ProResError, "unresolved die wrapper"):
            P.extract(bytes(patched), chip=0x6031)

    def test_t6031_context_calls_that_may_be_this_chip(self):
        # A call whose x0 comes from a register may be this chip's: it must agree.
        _tables, raw = self.t6031_image(inits=((0x6031, 0), (0x6032, 0), (None, 1)))
        with self.assertRaisesRegex(P.ProResError, "unresolved die wrapper"):
            P.extract(raw, chip=0x6031)
        _tables, raw = self.t6031_image(inits=((0x6031, 0), (0x6032, 0), (None, 0)))
        self.assertIsNotNone(P.extract(raw, chip=0x6031))

    def test_t6031_context_argument_overwritten_by_a_load(self):
        # LDP x3, x1 after MOVZ x1: x1 at the call is not the constant.
        def build(pc):
            return struct.pack("<IIIII", 0x52800000 | 0x6031 << 5,  # MOVZ w0, #0x6031
                               0xD2800001,  # MOVZ x1, #0
                               0xA9400663,  # LDP x3, x1, [x19]
                               0x94000000 | ((INIT - pc - 12) >> 2) & 0x3FFFFFF,  # BL init
                               0xD65F03C0)
        _tables, raw = self.t6031_image(extra=[("_set_tunables_ldp", build)])
        self.assertNotIn(8, P._context(P._appleproreshw(raw), 0x6031)[0])
        with self.assertRaisesRegex(P.ProResError, "unresolved die wrapper"):
            P.extract(raw, chip=0x6031)

    def test_t6031_context_init_reached_other_than_by_a_call(self):
        # A tail branch to init, or its address taken, hides calls: no proof.
        def tail(pc):
            return struct.pack("<I", 0x14000000 | ((INIT - pc) >> 2) & 0x3FFFFFF)  # B init

        def address(pc):
            return struct.pack("<III", adrp(16, pc, INIT),
                               0x91000210 | (INIT & 0xFFF) << 10,  # ADD x16, x16, #lo12
                               0xD65F03C0)
        for name, build in (("_tail", tail), ("_address", address)):
            _tables, raw = self.t6031_image(extra=[(name, build)])
            self.assertNotIn(8, P._context(P._appleproreshw(raw), 0x6031)[0], name)
            with self.assertRaisesRegex(P.ProResError, "unresolved die wrapper"):
                P.extract(raw, chip=0x6031)

    def test_t6031_context_init_with_a_narrow_store(self):
        # STRB w9, [x8, #8] in init: the field may not be the argument.
        _tables, raw = self.t6031_image()
        image_ = P._appleproreshw(raw)
        patched = bytearray(raw)
        struct.pack_into("<I", patched, image_.file_offset(INIT, 4) + 16, 0x39002109)
        self.assertNotIn(8, P._context(P._appleproreshw(bytes(patched)), 0x6031)[0])

    def test_t6031_context_only_from_device_getter(self):
        # x0 after a call to anything but a device getter is not the context.
        tables = [["prores", 1, rows(65, 5), True]]

        def build(pc, addresses):
            code = bytearray(tree_wrapper(pc, addresses, 0x6020, [], [(0x6031, 0)]))
            struct.pack_into("<I", code, 0, 0x94000000 | ((INIT - pc) >> 2) & 0x3FFFFFF)
            return bytes(code)
        raw = image(tables, [("prores", 9, 0x8132, 0)], inits=[(0x6031, 0)],
                    wrappers=[("_tunableh_die_0_x" + self.T6031_SUFFIXES[1], build)])
        with self.assertRaisesRegex(P.ProResError, "unresolved die wrapper"):
            P.extract(raw, chip=0x6031)

    def test_evaluate_signed_conditions(self):
        # (cond, first, second, taken): signed and unsigned orders differ.
        cases = [(0xC, 1, 0xFFFFFFFFFFFFFFFF, True), (0x8, 1, 0xFFFFFFFFFFFFFFFF, False),
                 (0xB, 0xFFFFFFFFFFFFFFFF, 1, True), (0x3, 0xFFFFFFFFFFFFFFFF, 1, False),
                 (0xD, 5, 5, True), (0xA, 4, 5, False), (0x0, 5, 5, True), (0x1, 5, 5, False),
                 (0x2, 5, 4, True), (0x9, 5, 4, False), (0xE, 0, 1, True)]
        for cond, first, second, taken in cases:
            self.assertEqual(P._condition(cond, (first, second, 64)), taken, hex(cond))
        self.assertTrue(P._condition(0xC, (1, 0xFFFFFFFF, 32)))
        self.assertIsNone(P._condition(0x0, None))

    def test_chip_comes_from_the_root_compatible(self):
        from unittest import mock
        for blob, expected in [
            (b"apple,j614s\0apple,t6040\0apple,arm-platform\0", 0x6040),
            (b"apple,j616c\0apple,t6041\0apple,arm-platform\0", 0x6041),
            (b"apple,j71\0apple,s5l8960x\0", None),
        ]:
            with mock.patch("builtins.open", mock.mock_open(read_data=blob)):
                self.assertEqual(P.chip(), expected)
        with mock.patch("builtins.open", side_effect=OSError):
            self.assertIsNone(P.chip())


if __name__ == "__main__":
    unittest.main()
