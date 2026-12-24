# SPDX-License-Identifier: MIT
"""ProRes engine power-up rows, read from this Mac's own kernel.

The Linux driver programs read-modify-write blocks every time the engine powers
up: SCODEC-system, ProRes core, the SCODEC AXI-to-fabric wrapper (empty on
T8152, where PMGR PSD firmware owns the wrapper), and on T6050, T8142 and
T8152 the SCODEC control block (CED plus SSW shifted by +0x1000). They live in macOS's
AppleProResHW kext, so they are rebuilt from the kernel cache of the Mac
itself into `apple/prores-t<soc>-init.bin` and never shipped.
On T6031, T6032, T6041 and T6050 the ProRes engine outside the SCODEC block has
its own AXI-to-fabric wrapper and gets a second container,
`apple/prores-t<soc>-standalone-init.bin`, with an empty system block, the
core rows and that wrapper's rows (STANDALONE_PROFILES). The core rows are the
SCODEC engine's, except on T6050, where the engine has its own.

The tables are found through the kext's own symbols, with no address,
offset, hash or value compiled in:

1. In the `com.apple.driver.AppleProResHW` fileset entry (or a thin kext
   image), each block family has `tunableh_<family>_figs_<n>.figs` tables and
   `tunableh_<family>_figs_<n>_apply_to` selectors. The selector for this
   engine materialises its SoC number (MOVZ) and reaches a table of its family
   (ADRP + ADD) on that SoC's branch. Shared families (CED and SSW) are scoped
   through the SCODEC default wrapper symbols that branch to them. On T6050
   two engines take ProRes core rows from different tables; the core is
   scoped the same way, through each ProRes engine's default wrapper.
2. A table is a run of 32-bit pointers, relative to the kernel collection,
   to `fig` entries whose symbol names carry the register offset, width,
   mask, value and getter. The collection base is inferred by matching a run
   against those symbols and reused across the remaining blocks.
   On T6031 and T6032 (M3 Max and M3 Ultra) the chip choice is not in the
   selectors but in the SCODEC engine's per-die default wrappers: each loads
   the chip ID from its context, walks a compare tree and, on the branch for
   this chip, materialises its table before a tail call to the apply helper.
   Those parts are resolved by evaluating the wrapper concretely for this
   chip; every wrapper that applies to it must pick the same table.
3. Each non-empty block must decode to exactly one table of exactly the count
   the driver expects, ending where the count ends, with 32-bit entries, a null
   getter, aligned and unique offsets inside the block's window, nonzero
   masks and values inside their masks.

A kernel without the kext or without a selector for this SoC yields None. One
with a selector but missing, damaged or duplicate tables raises ProResError,
with no fallback table. Errors never carry offsets, masks or values. The native
installer applies the same rule (macOS/Sources/AuroraFirmware/
ProResInitFirmware.swift).
"""
import re
import struct

NAME = "apple/prores-t6041-init.bin"
# The chips whose SoC carries an APRI-configured ProRes engine: T6031/T6032
# (M3 Max/Ultra) share the T6031 52/65/57 layout, T6040/T6041
# (M4 Pro/Max) share the T6041 layout, T8132 (M4) has its own 82/80/48 layout,
# T6050 (M5 Pro/Max) and T8142 (M5) have 4-block 82/80/62/12 and 82/80/38/12
# layouts, and T8152 (M6) has its own 4-block 82/80/0/12 layout. Kernel caches carry
# tables for multiple chips, so rows are collected only on these chips, keyed
# on this Mac's chip ID, never on a board list. The native installer's
# ProResInitFirmware.chipIDs is the same set; its tests fail if they drift.
CHIPS = frozenset({0x6031, 0x6032, 0x6040, 0x6041, 0x6050, 0x8132, 0x8142, 0x8152})
FILESET_ENTRY = "com.apple.driver.AppleProResHW"
SOC = 0x6041
MAX_FUNCTION_BYTES = 0x4000

# (block id, label, block offset limit, parts), in APRI v1 order.
# Each part is (family, count, part offset limit, offset shift, caller suffix)
# with an optional sixth field: RESOLVED parts take their table from the
# wrappers named by the caller suffix, evaluated for this chip, instead of
# from the family's selectors.
RESOLVED = True
BLOCKS = (
    (1, "SCODEC-system", 0x4000, (("scodec_sys", 82, 0x4000, 0, None),)),
    (2, "ProRes core", 0x4000, (("prores", 80, 0x4000, 0, None),)),
    (3, "SCODEC wrapper", 0x1000000, (("af_scodecaxi2af", 62, 0x1000000, 0, None),)),
)

T8132_BLOCKS = (
    (1, "SCODEC-system", 0x4000, (("scodec_sys", 82, 0x4000, 0, None),)),
    (2, "ProRes core", 0x4000, (("prores", 80, 0x4000, 0, None),)),
    (3, "SCODEC wrapper", 0x1000000, (("af_scodecaxi2af", 48, 0x1000000, 0, None),)),
)

# The SCODEC control block: CED rows, then the SSW row shifted by +0x1000.
CONTROL = (4, "SCODEC control", 0x2000, (
    ("ced", 11, 0x1000, 0, "_scodec_ced_default_apply_to"),
    ("ssw", 1, 0x1000, 0x1000, "_scodec_sys_ssw_default_apply_to"),
))

T6050_BLOCKS = (
    (1, "SCODEC-system", 0x4000, (("scodec_sys", 82, 0x4000, 0, None),)),
    (2, "ProRes core", 0x4000, (("prores", 80, 0x4000, 0, "_s_codec_prores0_default_apply_to"),)),
    (3, "SCODEC wrapper", 0x1000000, (("af_scodecaxi2af", 62, 0x1000000, 0, None),)),
    CONTROL,
)

T8142_BLOCKS = (
    (1, "SCODEC-system", 0x4000, (("scodec_sys", 82, 0x4000, 0, None),)),
    (2, "ProRes core", 0x4000, (("prores", 80, 0x4000, 0, None),)),
    (3, "SCODEC wrapper", 0x1000000, (("af_scodecaxi2af", 38, 0x1000000, 0, None),)),
    CONTROL,
)

T8152_BLOCKS = (
    (1, "SCODEC-system", 0x4000, (("scodec_sys", 82, 0x4000, 0, None),)),
    (2, "ProRes core", 0x4000, (("prores", 80, 0x4000, 0, None),)),
    (3, "SCODEC wrapper", 0x1000000, ()),
    CONTROL,
)

# T6031 and T6032: the SCODEC engine's die wrappers choose every table.
T6031_BLOCKS = (
    (1, "SCODEC-system", 0x4000, (
        ("scodec_sys", 52, 0x4000, 0, "_s_codec_scodec_sys_default_apply_to", RESOLVED),)),
    (2, "ProRes core", 0x4000, (
        ("prores", 65, 0x4000, 0, "_s_codec_prores0_default_apply_to", RESOLVED),)),
    (3, "SCODEC wrapper", 0x1000000, (
        ("af_scodecaxi2af", 57, 0x1000000, 0,
         "_s_codec_af_scodecaxi2af_top_af_scodecaxi2af_default_apply_to", RESOLVED),)),
)

# The engine outside the SCODEC block (T6031/T6032 apr1 and apr3, T6041 and T6050 apr1):
# no SCODEC-system window, the SCODEC engine's core rows and its own
# AXI-to-fabric wrapper. Its container keeps the three-block layout with an
# empty system block. On T6031 and T6032 its own die wrappers choose the
# tables, as for the SCODEC engine.
T6031_STANDALONE_BLOCKS = (
    (1, "SCODEC-system", 0x4000, ()),
    (2, "ProRes core", 0x4000, (
        ("prores", 65, 0x4000, 0, "_sprotop_prores_default_apply_to", RESOLVED),)),
    (3, "ProRes wrapper", 0x1000000, (
        ("af_proresaxi2af", 35, 0x1000000, 0,
         "_sprotop_prores_axi2af_af_proresaxi2af_default_apply_to", RESOLVED),)),
)

T6041_STANDALONE_BLOCKS = (
    (1, "SCODEC-system", 0x4000, ()),
    (2, "ProRes core", 0x4000, (("prores", 80, 0x4000, 0, None),)),
    (3, "ProRes wrapper", 0x1000000, (("af_proresaxi2af", 47, 0x1000000, 0, None),)),
)

# T6050 has two tables for the core and two for this wrapper, whose second one
# only turns on parity checks. The engine's default wrappers pick the right two.
T6050_STANDALONE_BLOCKS = (
    (1, "SCODEC-system", 0x4000, ()),
    (2, "ProRes core", 0x4000, (
        ("prores", 80, 0x4000, 0, "_sprotop_prores_default_apply_to"),)),
    (3, "ProRes wrapper", 0x1000000, (
        ("af_proresaxi2af", 47, 0x1000000, 0,
         "_sprotop_prores_axi2af_af_proresaxi2af_default_apply_to"),)),
)

STANDALONE_PROFILES = {
    0x6031: ("apple/prores-t6031-standalone-init.bin", 0x6031, T6031_STANDALONE_BLOCKS),
    0x6032: ("apple/prores-t6031-standalone-init.bin", 0x6031, T6031_STANDALONE_BLOCKS),
    0x6041: ("apple/prores-t6041-standalone-init.bin", 0x6041, T6041_STANDALONE_BLOCKS),
    0x6050: ("apple/prores-t6050-standalone-init.bin", 0x6050, T6050_STANDALONE_BLOCKS),
}

PROFILES = {
    0x6031: ("apple/prores-t6031-init.bin", 0x6031, T6031_BLOCKS),
    0x6032: ("apple/prores-t6031-init.bin", 0x6031, T6031_BLOCKS),
    0x6040: ("apple/prores-t6041-init.bin", 0x6041, BLOCKS),
    0x6041: ("apple/prores-t6041-init.bin", 0x6041, BLOCKS),
    0x6050: ("apple/prores-t6050-init.bin", 0x6050, T6050_BLOCKS),
    0x8132: ("apple/prores-t8132-init.bin", 0x8132, T8132_BLOCKS),
    0x8142: ("apple/prores-t8142-init.bin", 0x8142, T8142_BLOCKS),
    0x8152: ("apple/prores-t8152-init.bin", 0x8152, T8152_BLOCKS),
}


def name_for(chip_id, standalone=False):
    """The vendor firmware path for `chip_id` (for its engine outside the
    SCODEC block when `standalone`), or None if unsupported."""
    entry = (STANDALONE_PROFILES if standalone else PROFILES).get(chip_id)
    return entry[0] if entry is not None else None

FIG = re.compile(r"_?fig_([0-9a-fA-F]+)_([0-9]+)_([0-9a-fA-F]+)_([0-9a-fA-F]+)_([A-Za-z0-9_]+)")


class ProResError(Exception):
    """An extraction failure, safe to print."""


def _u32(data, offset):
    if offset < 0 or offset + 4 > len(data):
        raise ProResError("malformed AppleProResHW image: truncated structure")
    return struct.unpack_from("<I", data, offset)[0]


def _u64(data, offset):
    return _u32(data, offset) | _u32(data, offset + 4) << 32


def _string(data, offset, end):
    if offset < 0 or offset >= end or end > len(data):
        raise ProResError("malformed AppleProResHW image: invalid string")
    stop = data.find(b"\0", offset, end)
    if stop < 0:
        raise ProResError("malformed AppleProResHW image: invalid string")
    try:
        return data[offset:stop].decode("utf-8")
    except UnicodeDecodeError:
        raise ProResError("malformed AppleProResHW image: invalid string") from None


def _matches(name, family, suffix):
    pattern = r"_?tunableh_" + re.escape(family) + r"_figs_[0-9]+" + re.escape(suffix)
    return re.fullmatch(pattern, name) is not None


class _Image:
    def __init__(self, data, header=0, bias=0):
        self.data = data
        self.sections = []  # (index, address, size, file offset)
        self.symbols = []  # (name, value, section)
        self.fileset = []  # (name, header offset)
        if _u32(data, header) != 0xFEEDFACF:
            raise ProResError("malformed AppleProResHW image: not a little-endian 64-bit Mach-O")
        self.filetype = _u32(data, header + 12)
        ncmds = _u32(data, header + 16)
        end = header + 32 + _u32(data, header + 20)
        if end > len(data):
            raise ProResError("malformed AppleProResHW image: truncated load commands")
        command = header + 32
        symtab = None
        for _ in range(ncmds):
            if command + 8 > end:
                raise ProResError("malformed AppleProResHW image: truncated load command")
            cmd, size = struct.unpack_from("<II", data, command)
            if size < 8 or command + size > end:
                raise ProResError("malformed AppleProResHW image: invalid load command size")
            if cmd == 0x19:  # LC_SEGMENT_64
                count = _u32(data, command + 64) if size >= 72 else -1
                if count < 0 or 72 + count * 80 > size:
                    raise ProResError("malformed AppleProResHW image: short section table")
                for number in range(count):
                    entry = command + 72 + number * 80
                    self.sections.append((len(self.sections) + 1, _u64(data, entry + 32),
                                          _u64(data, entry + 40), bias + _u32(data, entry + 48)))
            elif cmd == 0x2:  # LC_SYMTAB
                if size < 24:
                    raise ProResError("malformed AppleProResHW image: short symbol table command")
                symtab = struct.unpack_from("<IIII", data, command + 8)
            elif cmd == 0x80000035:  # LC_FILESET_ENTRY
                if size < 32:
                    raise ProResError("malformed AppleProResHW image: short fileset entry")
                offset = _u64(data, command + 16)
                if offset >= len(data):
                    raise ProResError("malformed AppleProResHW image: fileset entry outside input")
                name = _string(data, command + _u32(data, command + 24), command + size)
                self.fileset.append((name, offset))
            command += size
        if symtab is not None:
            symoff, nsyms, stroff, strsize = symtab
            symoff += bias
            stroff += bias
            if symoff < 0 or symoff + nsyms * 16 > len(data):
                raise ProResError("malformed AppleProResHW image: symbol table outside the input")
            if stroff < 0 or stroff + strsize > len(data):
                raise ProResError("malformed AppleProResHW image: string table outside the input")
            for index in range(nsyms):
                strx, n_type, n_sect, _desc, value = struct.unpack_from(
                    "<IBBHQ", data, symoff + index * 16)
                # Skip debugger (stab) entries and unnamed symbols.
                if strx == 0 or strx >= strsize or n_type & 0xE0:
                    continue
                self.symbols.append((_string(data, stroff + strx, stroff + strsize), value, n_sect))

    def file_offset(self, address, size):
        for _index, start, length, offset in self.sections:
            if start <= address and address + size <= start + length:
                position = offset + address - start
                return position if 0 <= position <= len(self.data) - size else None
        return None

    def end(self, value, section):
        later = [v for _n, v, s in self.symbols if s == section and v > value]
        if later:
            return min(later)
        for index, start, length, _offset in self.sections:
            if index == section:
                return start + length
        return None

    def figs(self):
        result, ambiguous = {}, set()
        for name, value, _section in self.symbols:
            match = FIG.fullmatch(name)
            if not match:
                continue
            offset, _width, mask, fig_value, getter = match.groups()
            item = (int(offset, 16), int(mask, 16), int(fig_value, 16), getter)
            if value in result and result[value] != item:
                ambiguous.add(value)
            else:
                result[value] = item
        for value in ambiguous:
            result.pop(value, None)
        return result


def _appleproreshw(data):
    root = _Image(data)
    entries = [offset for name, offset in root.fileset if name == FILESET_ENTRY]
    if root.filetype != 0xC and not entries:
        if any(_matches(name, "prores", "_apply_to") for name, _v, _s in root.symbols):
            return root
        return None
    if not entries:
        return None
    if len(entries) != 1:
        raise ProResError(f"malformed AppleProResHW image: {len(entries)} AppleProResHW entries")
    # Fileset entries keep either collection-wide or entry-relative offsets.
    choices = []
    for bias in (0, entries[0]):
        try:
            image = _Image(data, entries[0], bias)
        except ProResError:
            continue
        if any(_matches(name, "prores", ".figs") for name, _v, _s in image.symbols):
            choices.append(image)
    if len(choices) != 1:
        raise ProResError("malformed AppleProResHW image: unresolved AppleProResHW entry")
    return choices[0]


def _movz(code, immediate):
    for position in range(0, len(code) - 3, 4):
        instruction = struct.unpack_from("<I", code, position)[0]
        if instruction & 0x7F800000 != 0x52800000:
            continue
        shift = (instruction >> 21) & 3
        if ((instruction >> 5) & 0xFFFF) << (shift * 16) == immediate:
            return True
    return False


def _references(code, address, soc=None):
    if soc is None:
        result = set()
        for position in range(0, len(code) - 7, 4):
            first, second = struct.unpack_from("<II", code, position)
            if first & 0x9F000000 != 0x90000000 or second & 0x7F000000 != 0x11000000:
                continue
            if (second >> 5) & 0x1F != first & 0x1F:
                continue
            raw = ((first >> 5) & 0x7FFFF) << 2 | (first >> 29) & 3
            pages = (raw ^ 0x100000) - 0x100000
            immediate = (second >> 10) & 0xFFF
            if second & (1 << 22):
                immediate <<= 12
            pc = address + position
            result.add(((pc & ~0xFFF) + (pages << 12) + immediate) & 0xFFFFFFFFFFFFFFFF)
        return result

    # Walk reachable paths when the SoC matches `soc`, following B.EQ/B.NE
    # resolved against MOVZ-loaded chip IDs so multi-chip selectors only yield
    # the table for `soc`.
    result, visited = set(), set()
    stack = [(0, (), None)]
    limit = len(code)
    steps = 0
    while stack and steps < limit * 4:
        steps += 1
        pos, regs_t, cmp_eq = stack.pop()
        if pos < 0 or pos + 4 > limit:
            continue
        state = (pos, cmp_eq)
        if state in visited:
            continue
        visited.add(state)
        regs = dict(regs_t)
        ins = struct.unpack_from("<I", code, pos)[0]
        if pos + 8 <= limit and ins & 0x9F000000 == 0x90000000:
            nxt = struct.unpack_from("<I", code, pos + 4)[0]
            if nxt & 0x7F000000 == 0x11000000 and ((nxt >> 5) & 0x1F) == (ins & 0x1F):
                raw = ((ins >> 5) & 0x7FFFF) << 2 | (ins >> 29) & 3
                pages = (raw ^ 0x100000) - 0x100000
                immediate = (nxt >> 10) & 0xFFF
                if nxt & (1 << 22):
                    immediate <<= 12
                pc = address + pos
                result.add(((pc & ~0xFFF) + (pages << 12) + immediate) & 0xFFFFFFFFFFFFFFFF)
        if ins & 0x7F800000 == 0x52800000:  # MOVZ
            rd = ins & 0x1F
            shift = (ins >> 21) & 3
            regs[rd] = ((ins >> 5) & 0xFFFF) << (shift * 16)
            stack.append((pos + 4, tuple(sorted(regs.items())), cmp_eq))
        elif ins & 0x7F20001F == 0x6B00001F:  # CMP reg, reg (SUBS WZR/XZR)
            rn = (ins >> 5) & 0x1F
            rm = (ins >> 16) & 0x1F
            if rn in regs and rm not in regs:
                new_eq = regs[rn] == soc
            elif rm in regs and rn not in regs:
                new_eq = regs[rm] == soc
            else:
                new_eq = None
            stack.append((pos + 4, regs_t, new_eq))
        elif ins & 0xFF000010 == 0x54000000:  # B.cond
            cond = ins & 0xF
            imm19 = (ins >> 5) & 0x7FFFF
            if imm19 & 0x40000:
                imm19 -= 0x80000
            target = pos + imm19 * 4
            if cond == 0 and cmp_eq is not None:
                stack.append((target if cmp_eq else pos + 4, regs_t, None))
            elif cond == 1 and cmp_eq is not None:
                stack.append((pos + 4 if cmp_eq else target, regs_t, None))
            else:
                stack.append((pos + 4, regs_t, None))
                stack.append((target, regs_t, None))
        elif ins & 0xFC000000 == 0x14000000:  # B
            imm26 = ins & 0x3FFFFFF
            if imm26 & 0x2000000:
                imm26 -= 0x4000000
            target = pos + imm26 * 4
            if 0 <= target < limit:
                stack.append((target, regs_t, None))
        elif (ins & 0xFFFFF000 == 0xD65F0000  # RET / RETAA / RETAB
              or ins & 0xFFE0001F == 0x5520001F):  # RETAASPPC / RETABSPPC
            continue
        elif ins & 0x7E000000 == 0x34000000:  # CBZ / CBNZ
            imm19 = (ins >> 5) & 0x7FFFF
            if imm19 & 0x40000:
                imm19 -= 0x80000
            stack.append((pos + 4, regs_t, None))
            stack.append((pos + imm19 * 4, regs_t, None))
        elif ins & 0x7E000000 == 0x36000000:  # TBZ / TBNZ
            imm14 = (ins >> 5) & 0x3FFF
            if imm14 & 0x2000:
                imm14 -= 0x4000
            stack.append((pos + 4, regs_t, None))
            stack.append((pos + imm14 * 4, regs_t, None))
        else:
            # Any other flag-setting instruction (CMP imm, ADDS/SUBS/ANDS/TST)
            # invalidates the previous chip comparison.
            if (ins & 0x3F000000 in (0x2B000000, 0x31000000)
                    or ins & 0x7F000000 in (0x6A000000, 0x72000000)):
                cmp_eq = None
            stack.append((pos + 4, regs_t, cmp_eq))
    return result


def _caller_targets(image, suffix):
    targets = set()
    for name, value, section in image.symbols:
        rest = name[1:] if name.startswith("_") else name
        if not (rest.startswith("tunableh_") and rest.endswith(suffix)):
            continue
        end = image.end(value, section)
        if end is None or end <= value or end - value > MAX_FUNCTION_BYTES:
            continue
        start = image.file_offset(value, end - value)
        if start is None:
            continue
        code = image.data[start:start + end - value]
        for pos in range(0, len(code) - 3, 4):
            ins = struct.unpack_from("<I", code, pos)[0]
            if ins & 0x7C000000 != 0x14000000:  # B / BL
                continue
            imm26 = ins & 0x3FFFFFF
            if imm26 & 0x2000000:
                imm26 -= 0x4000000
            targets.add((value + pos + imm26 * 4) & 0xFFFFFFFFFFFFFFFF)
    return targets


def _function(image, value, section):
    """The code of the function at `value`, or None when it is not a plausible one."""
    end = image.end(value, section)
    if end is None or end <= value or end - value > MAX_FUNCTION_BYTES:
        return None
    start = image.file_offset(value, end - value)
    if start is None:
        return None
    return image.data[start:start + (end - value) // 4 * 4]


def _branch_target(ins, pos):
    """The target of a direct branch at `pos` (B, BL, B.cond, CBZ/CBNZ, TBZ/TBNZ), else None."""
    if ins & 0x7C000000 == 0x14000000:  # B / BL
        return pos + (((ins & 0x3FFFFFF) ^ 0x2000000) - 0x2000000) * 4
    if ins & 0xFF000010 == 0x54000000 or ins & 0x7E000000 == 0x34000000:  # B.cond, CBZ/CBNZ
        return pos + ((((ins >> 5) & 0x7FFFF) ^ 0x40000) - 0x40000) * 4
    if ins & 0x7E000000 == 0x36000000:  # TBZ / TBNZ
        return pos + ((((ins >> 5) & 0x3FFF) ^ 0x2000) - 0x2000) * 4
    return None


def _is_load_store(ins):
    return ins & 0x0A000000 == 0x08000000


def _written(ins):
    """The registers `ins` may write, conservatively: its destination, and for
    loads and stores a write-back base, and for loads both target registers."""
    if not _is_load_store(ins):
        return {ins & 0x1F}
    written = {(ins >> 5) & 0x1F}
    if ins & (1 << 22):  # loads
        written |= {ins & 0x1F, (ins >> 10) & 0x1F}
    return written


def _stores_arguments(code):
    """True when `code` stores x0..x7, unchanged, in order, at byte offsets
    0..56 of one base register in straight-line code, and touches nothing else
    below offset 64 through that base before the base is written again."""
    words = struct.unpack(f"<{len(code) // 4}I", code)
    expected = [(k * 16, 2 * k, 2 * k + 1) for k in range(4)]
    for start, word in enumerate(words):
        if word & 0xFFC00000 != 0xA9000000:  # STP Xt, Xt2, [Xn, #imm]
            continue
        base, seen, last = (word >> 5) & 0x1F, [], start
        for index in range(start, len(words)):
            ins = words[index]
            if _branch_target(ins, 0) is not None or ins & 0xFE000000 == 0xD6000000:
                break  # the end of the straight-line code (RET included)
            if _is_load_store(ins) and (ins >> 5) & 0x1F == base:
                if ins & 0xFFC00000 == 0xA9000000:
                    seen.append((((((ins >> 15) & 0x7F) ^ 0x40) - 0x40) * 8,
                                 ins & 0x1F, (ins >> 10) & 0x1F))
                    last = index
                elif not (ins & 0xFFC00000 == 0xF9000000 and ((ins >> 10) & 0xFFF) * 8 >= 64):
                    seen = None  # any other access through the base
                    break
            elif base in _written(ins):
                break  # what follows goes through another address
        if seen is None or sorted(seen) != expected:
            continue
        # No argument register may change before its store.
        if any(not (_is_load_store(ins) and not ins & (1 << 22)) and _written(ins) & set(range(8))
               for ins in words[:last]):
            continue
        return True
    return False


def _context(image, chip):
    """What the die wrappers may read from the chip context for `chip`: the
    fields the image proves, by byte offset, and the functions that return
    the context. The chip ID is at offset 0. _tunableh_init stores its
    arguments x0..x7 at offsets 0..56. Another field is known only when the
    image has calls to it with `chip` in x0 and every call that may be for
    `chip` (its x0 is `chip` or unknown) sets that argument to the same
    constant in the straight-line code before the call. A tail branch to it,
    or its address taken, leaves every other field unknown. Only a call to a
    tunableh device getter leaves the context in x0."""
    fields = {0: chip}
    getters = {value for name, value, _s in image.symbols
               if re.fullmatch(r"_?tunableh_(chip_family_)?device", name)}
    inits = [(value, section) for name, value, section in image.symbols
             if name in ("_tunableh_init", "tunableh_init")]
    init_code = _function(image, *inits[0]) if len(inits) == 1 else None
    if init_code is None or not _stores_arguments(init_code):
        return fields, getters
    init = inits[0][0]
    calls, escapes = [], False
    for _name, value, section in image.symbols:
        code = _function(image, value, section)
        if code is None:
            continue
        words = struct.unpack(f"<{len(code) // 4}I", code)
        labels = {_branch_target(word, index * 4) for index, word in enumerate(words)}
        pages = {}
        for index, word in enumerate(words):
            target = _branch_target(word, index * 4)
            if word & 0x9F000000 == 0x90000000:  # ADRP
                raw = ((word >> 5) & 0x7FFFF) << 2 | (word >> 29) & 3
                pages[word & 0x1F] = ((((value + index * 4) & ~0xFFF)
                                       + (((raw ^ 0x100000) - 0x100000) << 12))
                                      & 0xFFFFFFFFFFFFFFFF)
            elif word & 0x7F800000 == 0x11000000 and (word >> 5) & 0x1F in pages:  # ADD imm
                if pages[(word >> 5) & 0x1F] + ((word >> 10) & 0xFFF) == init:
                    escapes = True
            elif word & 0x9F000000 == 0x10000000:  # ADR
                raw = ((word >> 5) & 0x7FFFF) << 2 | (word >> 29) & 3
                if value + index * 4 + ((raw ^ 0x100000) - 0x100000) == init:
                    escapes = True
            if target is None or value + target != init:
                continue
            if word & 0xFC000000 != 0x94000000:  # a branch to init that is not a call
                escapes = True
                continue
            args, back = {}, index - 1
            while back >= 0:
                ins = words[back]
                if (_branch_target(ins, back * 4) is not None
                        or ins & 0xFE000000 == 0xD6000000  # branches to a register
                        or ins & 0xFFFFFF3F == 0xD503241F):  # BTI: a branch target
                    break
                if ins & 0x7F800000 == 0x52800000 and ins & 0x1F < 8:  # MOVZ
                    args.setdefault(ins & 0x1F, ((ins >> 5) & 0xFFFF) << ((ins >> 21) & 3) * 16)
                elif ins & 0x7FFFFFE0 == 0x2A1F03E0 and ins & 0x1F < 8:  # MOV Rd, ZR
                    args.setdefault(ins & 0x1F, 0)
                else:
                    for register in _written(ins):
                        if register < 8:
                            args.setdefault(register, None)
                if back * 4 in labels:
                    break
                back -= 1
            calls.append(args)
    mine = [args for args in calls if args.get(0) == chip]
    maybe = mine + [args for args in calls if args.get(0) is None]
    if escapes or not mine:
        return fields, getters
    for register in range(1, 8):
        values = {args.get(register) for args in maybe}
        if len(values) == 1 and None not in values:
            fields[register * 8] = values.pop()
    return fields, getters


# A register holding what a call returned: the chip context the wrappers read.
_CONTEXT = -1


def _unresolved():
    return ProResError("malformed AppleProResHW image: unresolved die wrapper")


def _evaluate(code, address, chip, context):
    """Run a die wrapper for `chip`. `context` is _context(): x0 after a call
    to a device getter is the chip context, and a load from it gives a field
    the image proves; any other field, or x0 after another call, is unknown,
    so a compare on it is unresolved. Returns the
    address in x2 at the tail branch out of the function, or None when the
    wrapper returns without one. A call made with a table in x2, a compare
    the wrapper cannot resolve or a branch to a register is an error. CBZ,
    CBNZ, TBZ and TBNZ on an unknown register follow both ways; paths that
    trap are dropped, and the paths left must agree."""
    limit = len(code)
    outcomes, visited = set(), set()
    stack = [(0, (), None)]
    steps = 0
    while stack:
        pos, regs_t, flags = stack.pop()
        while True:
            steps += 1
            if steps > limit * 4 or pos < 0 or pos + 4 > limit:
                raise _unresolved()
            state = (pos, regs_t, flags)
            if state in visited:
                break
            visited.add(state)
            regs = dict(regs_t)
            ins = struct.unpack_from("<I", code, pos)[0]
            width = 64 if ins & 0x80000000 else 32
            ones = (1 << width) - 1
            nxt = pos + 4
            if ins & 0x7F800000 == 0x52800000:  # MOVZ
                regs[ins & 0x1F] = (((ins >> 5) & 0xFFFF) << ((ins >> 21) & 3) * 16) & ones
            elif ins & 0x7F800000 == 0x72800000:  # MOVK
                shift = ((ins >> 21) & 3) * 16
                old = regs.pop(ins & 0x1F, None)
                if old is not None and old != _CONTEXT:
                    value = old & ~(0xFFFF << shift) | ((ins >> 5) & 0xFFFF) << shift
                    regs[ins & 0x1F] = value & ones
            elif ins & 0x7FE0FFE0 == 0x2A0003E0:  # MOV reg (ORR with XZR)
                value = regs.get((ins >> 16) & 0x1F)
                regs.pop(ins & 0x1F, None)
                if value == _CONTEXT and width == 64:
                    regs[ins & 0x1F] = _CONTEXT
                elif value is not None and value != _CONTEXT:
                    regs[ins & 0x1F] = value & ones
            elif ins & 0x9F000000 == 0x90000000:  # ADRP
                raw = ((ins >> 5) & 0x7FFFF) << 2 | (ins >> 29) & 3
                pages = (raw ^ 0x100000) - 0x100000
                regs[ins & 0x1F] = (((address + pos) & ~0xFFF) + (pages << 12)) & 0xFFFFFFFFFFFFFFFF
            elif ins & 0x7F800000 == 0x11000000:  # ADD (immediate)
                rn, rd = (ins >> 5) & 0x1F, ins & 0x1F
                value = regs.get(rn) if rn != 31 else None
                immediate = (ins >> 10) & 0xFFF
                if ins & (1 << 22):
                    immediate <<= 12
                if rd != 31:
                    regs.pop(rd, None)
                    if value is not None and value != _CONTEXT:
                        regs[rd] = (value + immediate) & ones
            elif ins & 0xFFC00000 == 0xF9400000:  # LDR Xt, [Xn, #imm]
                base = regs.get((ins >> 5) & 0x1F) if (ins >> 5) & 0x1F != 31 else None
                regs.pop(ins & 0x1F, None)
                if base == _CONTEXT and ((ins >> 10) & 0xFFF) * 8 in context[0]:
                    regs[ins & 0x1F] = context[0][((ins >> 10) & 0xFFF) * 8]
            elif ins & 0x7F20FC1F == 0x6B00001F:  # CMP reg, reg (no shift)
                first = regs.get((ins >> 5) & 0x1F) if (ins >> 5) & 0x1F != 31 else 0
                second = regs.get((ins >> 16) & 0x1F) if (ins >> 16) & 0x1F != 31 else 0
                flags = None
                if first not in (None, _CONTEXT) and second not in (None, _CONTEXT):
                    flags = (first & ones, second & ones, width)
            elif ins & 0x7F80001F == 0x7100001F:  # CMP imm
                first = regs.get((ins >> 5) & 0x1F) if (ins >> 5) & 0x1F != 31 else None
                immediate = (ins >> 10) & 0xFFF
                if ins & (1 << 22):
                    immediate <<= 12
                flags = None
                if first not in (None, _CONTEXT):
                    flags = (first & ones, immediate, width)
            elif ins & 0xFF000010 == 0x54000000:  # B.cond
                taken = _condition(ins & 0xF, flags)
                if taken is None:
                    raise _unresolved()
                if taken:
                    imm19 = (ins >> 5) & 0x7FFFF
                    nxt = pos + ((imm19 ^ 0x40000) - 0x40000) * 4
            elif ins & 0x7E000000 == 0x34000000:  # CBZ / CBNZ
                value = regs.get(ins & 0x1F)
                imm19 = (ins >> 5) & 0x7FFFF
                target = pos + ((imm19 ^ 0x40000) - 0x40000) * 4
                if value is None or value == _CONTEXT:
                    stack.append((target, tuple(sorted(regs.items())), flags))
                elif (value & ones == 0) != bool(ins & (1 << 24)):
                    nxt = target
            elif ins & 0x7E000000 == 0x36000000:  # TBZ / TBNZ
                value = regs.get(ins & 0x1F)
                imm14 = (ins >> 5) & 0x3FFF
                target = pos + ((imm14 ^ 0x2000) - 0x2000) * 4
                bit = (ins >> 31) << 5 | (ins >> 19) & 0x1F
                if value is None or value == _CONTEXT:
                    stack.append((target, tuple(sorted(regs.items())), flags))
                elif bool(value >> bit & 1) == bool(ins & (1 << 24)):
                    nxt = target
            elif ins & 0xFC000000 == 0x14000000:  # B
                imm26 = ins & 0x3FFFFFF
                target = pos + ((imm26 ^ 0x2000000) - 0x2000000) * 4
                if not 0 <= target < limit:
                    # The tail call to the apply helper, with the table in x2.
                    value = regs.get(2)
                    if value is None or value == _CONTEXT:
                        raise _unresolved()
                    outcomes.add(value)
                    break
                nxt = target
            elif ins & 0xFC000000 == 0x94000000:  # BL: a device getter returns the context
                if regs.get(2) not in (None, _CONTEXT):
                    # A table applied by a call: the wrapper picks more than one.
                    raise _unresolved()
                regs = {r: v for r, v in regs.items() if 19 <= r <= 29}
                if address + _branch_target(ins, pos) in context[1]:
                    regs[0] = _CONTEXT
                flags = None
            elif (ins & 0xFFFFF000 == 0xD65F0000  # RET / RETAA / RETAB
                  or ins & 0xFFE0001F == 0x5520001F):  # RETAASPPC / RETABSPPC
                outcomes.add(None)
                break
            elif ins & 0xFFE0001F == 0xD4200000 or ins & 0xFFFF0000 == 0:  # BRK / UDF
                break
            elif ins & 0xFE000000 == 0xD6000000:  # other branches to a register
                raise _unresolved()
            elif ins & 0xFFFFF01F == 0xD503201F:  # hints (BTI, PAC*SP, AUT*SP, NOP)
                pass
            else:
                # Anything else may write its destination registers and the flags.
                regs.pop(ins & 0x1F, None)
                if ins & 0x0A000000 == 0x08000000:  # loads and stores
                    regs.pop((ins >> 5) & 0x1F, None)
                    regs.pop((ins >> 10) & 0x1F, None)
                flags = None
            regs_t = tuple(sorted(regs.items()))
            pos = nxt
    if len(outcomes) != 1:
        raise _unresolved()
    return outcomes.pop()


def _condition(cond, flags):
    """Whether B.cond is taken after CMP `flags`, or None when unknown."""
    if cond >= 14:
        return True
    if flags is None:
        return None
    first, second, width = flags
    top = 1 << (width - 1)
    result = (first - second) & ((1 << width) - 1)
    n, z = bool(result & top), result == 0
    c = first >= second
    v = bool((first ^ second) & (first ^ result) & top)
    taken = (z, c, n, v, c and not z, n == v, n == v and not z)[cond >> 1]
    return taken if not cond & 1 else not taken


def _resolved(image, part, figs, chip, label, tag, known_base=None):
    """How many die wrappers named by the part's caller suffix apply to
    `chip`, and the table they pick, decoded. Only wrappers that hold the chip
    ID as an immediate are run: one that covers the chip by a range compare
    alone is skipped, not counted as disagreeing."""
    family, count, limit, _shift, suffix = part[:5]
    tables = {value for name, value, _s in image.symbols if _matches(name, family, ".figs")}
    applied, chosen = 0, set()
    context = _context(image, chip)
    for name, value, section in image.symbols:
        rest = name[1:] if name.startswith("_") else name
        if not (rest.startswith("tunableh_") and rest.endswith(suffix)):
            continue
        end = image.end(value, section)
        if end is None or end <= value or end - value > MAX_FUNCTION_BYTES:
            continue
        start = image.file_offset(value, end - value)
        if start is None:
            continue
        code = image.data[start:start + end - value]
        if not _movz(code, chip):
            continue
        target = _evaluate(code, value, chip, context)
        if target is None:
            continue
        applied += 1
        chosen.add(target)
    if len(chosen) > 1:
        raise ProResError(f"{label}: {tag} die wrappers disagree")
    found = []
    for address in chosen:
        decoded = None
        if address in tables:
            decoded = _decode(image, address, count, limit, figs, known_base=known_base)
        if decoded is not None:
            found.append(decoded)
    return applied, found


def _decode(image, address, count, limit, figs, known_base=None):
    start = image.file_offset(address, (count + 1) * 8)
    if start is None:
        return None
    # Collection-relative pointers: the low 32 bits of each 64-bit slot.
    pointers = [_u32(image.data, start + index * 8) for index in range(count + 1)]
    bases = [known_base] if known_base is not None else [fig - pointers[0] for fig in figs]
    decoded = {}
    for base in bases:
        if base + pointers[count] in figs:
            continue
        rows, offsets = [], set()
        for pointer in pointers[:count]:
            item = figs.get(base + pointer)
            if item is None:
                break
            offset, mask, value, getter = item
            if (getter != "null" or offset & 3 or offset >= limit or not mask
                    or mask > 0xFFFFFFFF or value & ~mask or offset in offsets):
                break
            offsets.add(offset)
            rows.append((offset, mask, value))
        if len(rows) == count:
            decoded[tuple(rows)] = base
    if len(decoded) != 1:
        return None
    rows, base = next(iter(decoded.items()))
    return base, rows


def _candidates(image, part, figs, soc=SOC, known_base=None):
    family, count, limit, _shift, caller_suffix = part
    tables = {value for name, value, _s in image.symbols if _matches(name, family, ".figs")}
    allowed = _caller_targets(image, caller_suffix) if caller_suffix is not None else None
    selectors, found = 0, {}
    for name, value, section in image.symbols:
        if not _matches(name, family, "_apply_to"):
            continue
        if allowed is not None and value not in allowed:
            continue
        end = image.end(value, section)
        if end is None or end <= value or end - value > MAX_FUNCTION_BYTES:
            continue
        start = image.file_offset(value, end - value)
        if start is None:
            continue
        code = image.data[start:start + end - value]
        if not _movz(code, soc):
            continue
        selectors += 1
        for address in _references(code, value, soc):
            if address in tables and address not in found:
                decoded = _decode(image, address, count, limit, figs, known_base=known_base)
                if decoded is not None:
                    found[address] = decoded
    return selectors, list(found.values())


def extract(kernel, chip=SOC, standalone=False):
    """The APRI container for `kernel` (an unwrapped kernel collection or a
    thin AppleProResHW image) for `chip`, or None when it has no matching
    ProRes engine. With `standalone`, the container for the chip's engine
    outside the SCODEC block (STANDALONE_PROFILES)."""
    profile = (STANDALONE_PROFILES if standalone else PROFILES).get(chip)
    if profile is None:
        return None
    _name, soc, blocks = profile
    tag = f"T{soc:04X}"
    image = _appleproreshw(kernel)
    if image is None:
        return None
    figs = image.figs()
    selected, selectors = [], 0
    collection_base = None
    for block_id, label, block_limit, parts in blocks:
        if not parts:
            selected.append((block_id, ()))
            continue
        combined, offsets = [], set()
        block_missing = False
        for part in parts:
            shift = part[3]
            if len(part) > 5 and part[5]:
                applied, tables = _resolved(image, part, figs, chip, label, tag,
                                            known_base=collection_base)
            else:
                applied, tables = _candidates(image, part[:5], figs, soc,
                                              known_base=collection_base)
            selectors += applied
            if not applied:
                block_missing = True
                continue
            if len(tables) != 1:
                raise ProResError(f"{label}: expected one {tag} table, found {len(tables)}")
            base, rows = tables[0]
            if collection_base is None:
                collection_base = base
            for offset, mask, value in rows:
                shifted = offset + shift
                if shifted >= block_limit or shifted in offsets:
                    raise ProResError(f"{label}: expected one {tag} table, found 0")
                offsets.add(shifted)
                combined.append((shifted, mask, value))
        if not block_missing:
            selected.append((block_id, tuple(combined)))
    if not selectors:
        return None
    if len(selected) != len(blocks):
        raise ProResError(f"malformed AppleProResHW image: "
                          f"{len(blocks) - len(selected)} {tag} block(s) without a selector")
    out = bytearray(struct.pack("<4sIII", b"APRI", 1, soc, len(blocks)))
    for block_id, rows in selected:
        out += struct.pack("<II", block_id, len(rows))
        for row in rows:
            out += struct.pack("<III", *row)
    return bytes(out)


def chip():
    """This Mac's chip ID (0x6041) from the device tree's root compatible
    (`apple,t6041`), or None."""
    try:
        with open("/proc/device-tree/compatible", "rb") as fd:
            compatible = fd.read(4096).split(b"\0")
    except OSError:
        return None
    for entry in compatible:
        found = re.fullmatch(rb"apple,t([0-9a-f]{4})", entry)
        if found:
            return int(found.group(1), 16)
    return None
