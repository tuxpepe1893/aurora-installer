// SPDX-License-Identifier: MIT
import Foundation

/// ProRes engine power-up rows, read from this Mac's own kernel.
///
/// The Linux driver programs read-modify-write blocks every time the engine
/// powers up: SCODEC-system, ProRes core, the SCODEC AXI-to-fabric wrapper
/// (empty on T8152, where PMGR PSD firmware owns the wrapper), and on T6050,
/// T8142 and T8152 the SCODEC control block (CED plus SSW shifted by
/// +0x1000). They live in macOS's AppleProResHW kext, so the installer
/// rebuilds them from the restore kernel cache it already reads for this Mac,
/// stores them in the vendor firmware package as
/// `apple/prores-t<soc>-init.bin` and never ships them.
/// On T6031, T6032, T6041 and T6050 the ProRes engine outside the SCODEC block
/// has its own AXI-to-fabric wrapper and gets a second container,
/// `apple/prores-t<soc>-standalone-init.bin`: an empty system block, the core
/// rows and that wrapper's rows (`standaloneProfile(forChipID:)`). The core
/// rows are the SCODEC engine's, except on T6050, where the engine has its own.
///
/// The tables are found through the kext's own symbols, with no address,
/// offset, hash or value compiled in:
///
/// 1. In the `com.apple.driver.AppleProResHW` fileset entry (or a thin kext
///    image), each block family has `tunableh_<family>_figs_<n>.figs` tables
///    and `tunableh_<family>_figs_<n>_apply_to` selectors. The selector for
///    this engine materialises its SoC number (MOVZ) and reaches a table of
///    its family (ADRP + ADD) on that SoC's branch. Shared families (CED and
///    SSW) are scoped through the SCODEC default wrapper symbols that branch
///    to them. On T6050 two engines take ProRes core rows from different
///    tables; the core is scoped the same way, through each ProRes engine's
///    default wrapper.
///
///    On T6031 and T6032 (M3 Max and M3 Ultra) the chip choice is not in the
///    selectors but in the SCODEC engine's per-die default wrappers: each
///    loads the chip ID from its context, walks a compare tree and, on the
///    branch for this chip, materialises its table before a tail call to the
///    apply helper. Those parts are resolved by evaluating the wrapper
///    concretely for this chip; every wrapper that applies to it must pick the
///    same table.
/// 2. A table is a run of 32-bit pointers, relative to the kernel
///    collection, to `fig` entries whose symbol names carry the register
///    offset, width, mask, value and getter. The collection base is inferred
///    by matching a run against those symbols and reused across the remaining
///    blocks.
/// 3. Each non-empty block must decode to exactly one table of exactly the
///    count the driver expects, ending where the count ends, with 32-bit
///    entries, a null getter, aligned and unique offsets inside the block's
///    window, nonzero masks and values inside their masks.
///
/// A kernel without the kext or without a selector for this SoC yields
/// nothing. One with a selector but missing, damaged or duplicate tables is an
/// error, with no fallback table. Errors never carry offsets, masks or values.
public enum ProResInitFirmware {
  /// The default vendor firmware path (T6041).
  public static let name = "apple/prores-t6041-init.bin"
  /// The chips whose SoC carries an APRI-configured ProRes engine: T6031/T6032
  /// (M3 Max/Ultra) share the T6031 52/65/57 layout, T6040/T6041
  /// (M4 Pro/Max) share the T6041 layout, T8132 (M4) has its own 82/80/48
  /// layout, T6050 (M5 Pro/Max) and T8142 (M5) have 4-block 82/80/62/12 and
  /// 82/80/38/12 layouts, and T8152 (M6) has its own 4-block 82/80/0/12
  /// layout. Kernel caches carry tables for multiple chips, so rows are
  /// collected only on a Mac with one of these chips, from the chip ID it
  /// already reads, never from a board list. asahi_firmware/prores.py `CHIPS` is the same set;
  /// ProResInitFirmwareTests fails if the two drift.
  public static let chipIDs: Set<UInt64> = [
    0x6031, 0x6032, 0x6040, 0x6041, 0x6050, 0x8132, 0x8142, 0x8152,
  ]

  public static func applies(toChipID chipID: UInt64) -> Bool { chipIDs.contains(chipID) }
  static let filesetEntry = "com.apple.driver.AppleProResHW"
  static let soc: UInt32 = 0x6041
  static let maximumFunctionBytes = 0x4000

  struct Part {
    let family: String
    let count: Int
    let offsetLimit: UInt64
    let offsetShift: UInt64
    let callerSuffix: String?
    /// The table comes from the wrappers named by `callerSuffix`, evaluated
    /// for this chip, instead of from the family's selectors.
    let resolved: Bool

    init(
      family: String, count: Int, offsetLimit: UInt64, offsetShift: UInt64 = 0,
      callerSuffix: String? = nil, resolved: Bool = false
    ) {
      self.family = family
      self.count = count
      self.offsetLimit = offsetLimit
      self.offsetShift = offsetShift
      self.callerSuffix = callerSuffix
      self.resolved = resolved
    }
  }

  struct Block {
    let identifier: UInt32
    let label: String
    let offsetLimit: UInt64
    let parts: [Part]
  }

  struct Profile {
    let name: String
    let soc: UInt32
    let blocks: [Block]
  }

  /// The APRI v1 blocks for T6041, in the order the driver applies them.
  static let blocks = [
    Block(
      identifier: 1, label: "SCODEC-system", offsetLimit: 0x4000,
      parts: [Part(family: "scodec_sys", count: 82, offsetLimit: 0x4000)]),
    Block(
      identifier: 2, label: "ProRes core", offsetLimit: 0x4000,
      parts: [Part(family: "prores", count: 80, offsetLimit: 0x4000)]),
    Block(
      identifier: 3, label: "SCODEC wrapper", offsetLimit: 0x100_0000,
      parts: [Part(family: "af_scodecaxi2af", count: 62, offsetLimit: 0x100_0000)]),
  ]

  static let t8132Blocks = [
    Block(
      identifier: 1, label: "SCODEC-system", offsetLimit: 0x4000,
      parts: [Part(family: "scodec_sys", count: 82, offsetLimit: 0x4000)]),
    Block(
      identifier: 2, label: "ProRes core", offsetLimit: 0x4000,
      parts: [Part(family: "prores", count: 80, offsetLimit: 0x4000)]),
    Block(
      identifier: 3, label: "SCODEC wrapper", offsetLimit: 0x100_0000,
      parts: [Part(family: "af_scodecaxi2af", count: 48, offsetLimit: 0x100_0000)]),
  ]

  /// The SCODEC control block: CED rows, then the SSW row shifted by +0x1000.
  static let control = Block(
    identifier: 4, label: "SCODEC control", offsetLimit: 0x2000,
    parts: [
      Part(
        family: "ced", count: 11, offsetLimit: 0x1000, offsetShift: 0,
        callerSuffix: "_scodec_ced_default_apply_to"),
      Part(
        family: "ssw", count: 1, offsetLimit: 0x1000, offsetShift: 0x1000,
        callerSuffix: "_scodec_sys_ssw_default_apply_to"),
    ])

  static let t6050Blocks = [
    Block(
      identifier: 1, label: "SCODEC-system", offsetLimit: 0x4000,
      parts: [Part(family: "scodec_sys", count: 82, offsetLimit: 0x4000)]),
    Block(
      identifier: 2, label: "ProRes core", offsetLimit: 0x4000,
      parts: [
        Part(
          family: "prores", count: 80, offsetLimit: 0x4000, offsetShift: 0,
          callerSuffix: "_s_codec_prores0_default_apply_to")
      ]),
    Block(
      identifier: 3, label: "SCODEC wrapper", offsetLimit: 0x100_0000,
      parts: [Part(family: "af_scodecaxi2af", count: 62, offsetLimit: 0x100_0000)]),
    control,
  ]

  static let t8142Blocks = [
    Block(
      identifier: 1, label: "SCODEC-system", offsetLimit: 0x4000,
      parts: [Part(family: "scodec_sys", count: 82, offsetLimit: 0x4000)]),
    Block(
      identifier: 2, label: "ProRes core", offsetLimit: 0x4000,
      parts: [Part(family: "prores", count: 80, offsetLimit: 0x4000)]),
    Block(
      identifier: 3, label: "SCODEC wrapper", offsetLimit: 0x100_0000,
      parts: [Part(family: "af_scodecaxi2af", count: 38, offsetLimit: 0x100_0000)]),
    control,
  ]

  static let t8152Blocks = [
    Block(
      identifier: 1, label: "SCODEC-system", offsetLimit: 0x4000,
      parts: [Part(family: "scodec_sys", count: 82, offsetLimit: 0x4000)]),
    Block(
      identifier: 2, label: "ProRes core", offsetLimit: 0x4000,
      parts: [Part(family: "prores", count: 80, offsetLimit: 0x4000)]),
    Block(identifier: 3, label: "SCODEC wrapper", offsetLimit: 0x100_0000, parts: []),
    control,
  ]

  /// T6031 and T6032: the SCODEC engine's die wrappers choose every table.
  static let t6031Blocks = [
    Block(
      identifier: 1, label: "SCODEC-system", offsetLimit: 0x4000,
      parts: [
        Part(
          family: "scodec_sys", count: 52, offsetLimit: 0x4000,
          callerSuffix: "_s_codec_scodec_sys_default_apply_to", resolved: true)
      ]),
    Block(
      identifier: 2, label: "ProRes core", offsetLimit: 0x4000,
      parts: [
        Part(
          family: "prores", count: 65, offsetLimit: 0x4000,
          callerSuffix: "_s_codec_prores0_default_apply_to", resolved: true)
      ]),
    Block(
      identifier: 3, label: "SCODEC wrapper", offsetLimit: 0x100_0000,
      parts: [
        Part(
          family: "af_scodecaxi2af", count: 57, offsetLimit: 0x100_0000,
          callerSuffix: "_s_codec_af_scodecaxi2af_top_af_scodecaxi2af_default_apply_to",
          resolved: true)
      ]),
  ]

  /// The engine outside the SCODEC block (T6031/T6032 apr1 and apr3, T6041 and
  /// T6050 apr1): no SCODEC-system window, the core rows and its own
  /// AXI-to-fabric wrapper, in the three-block layout with an empty system
  /// block. On T6031 and T6032 its own die wrappers choose the tables.
  static let t6031StandaloneBlocks = [
    Block(identifier: 1, label: "SCODEC-system", offsetLimit: 0x4000, parts: []),
    Block(
      identifier: 2, label: "ProRes core", offsetLimit: 0x4000,
      parts: [
        Part(
          family: "prores", count: 65, offsetLimit: 0x4000,
          callerSuffix: "_sprotop_prores_default_apply_to", resolved: true)
      ]),
    Block(
      identifier: 3, label: "ProRes wrapper", offsetLimit: 0x100_0000,
      parts: [
        Part(
          family: "af_proresaxi2af", count: 35, offsetLimit: 0x100_0000,
          callerSuffix: "_sprotop_prores_axi2af_af_proresaxi2af_default_apply_to",
          resolved: true)
      ]),
  ]

  static let t6041StandaloneBlocks = [
    Block(identifier: 1, label: "SCODEC-system", offsetLimit: 0x4000, parts: []),
    Block(
      identifier: 2, label: "ProRes core", offsetLimit: 0x4000,
      parts: [Part(family: "prores", count: 80, offsetLimit: 0x4000)]),
    Block(
      identifier: 3, label: "ProRes wrapper", offsetLimit: 0x100_0000,
      parts: [Part(family: "af_proresaxi2af", count: 47, offsetLimit: 0x100_0000)]),
  ]

  /// T6050 has two tables for the core and two for this wrapper, whose second
  /// one only turns on parity checks. The engine's default wrappers pick the
  /// right two.
  static let t6050StandaloneBlocks = [
    Block(identifier: 1, label: "SCODEC-system", offsetLimit: 0x4000, parts: []),
    Block(
      identifier: 2, label: "ProRes core", offsetLimit: 0x4000,
      parts: [
        Part(
          family: "prores", count: 80, offsetLimit: 0x4000,
          callerSuffix: "_sprotop_prores_default_apply_to")
      ]),
    Block(
      identifier: 3, label: "ProRes wrapper", offsetLimit: 0x100_0000,
      parts: [
        Part(
          family: "af_proresaxi2af", count: 47, offsetLimit: 0x100_0000,
          callerSuffix: "_sprotop_prores_axi2af_af_proresaxi2af_default_apply_to")
      ]),
  ]

  /// The container for the chip's engine outside the SCODEC block, if it has one.
  static func standaloneProfile(forChipID chipID: UInt64) -> Profile? {
    switch chipID {
    case 0x6031, 0x6032:
      return Profile(
        name: "apple/prores-t6031-standalone-init.bin", soc: 0x6031,
        blocks: t6031StandaloneBlocks)
    case 0x6041:
      return Profile(
        name: "apple/prores-t6041-standalone-init.bin", soc: 0x6041,
        blocks: t6041StandaloneBlocks)
    case 0x6050:
      return Profile(
        name: "apple/prores-t6050-standalone-init.bin", soc: 0x6050,
        blocks: t6050StandaloneBlocks)
    default:
      return nil
    }
  }

  static func profile(forChipID chipID: UInt64) -> Profile? {
    switch chipID {
    case 0x6031, 0x6032:
      return Profile(name: "apple/prores-t6031-init.bin", soc: 0x6031, blocks: t6031Blocks)
    case 0x6040, 0x6041:
      return Profile(name: "apple/prores-t6041-init.bin", soc: 0x6041, blocks: blocks)
    case 0x6050:
      return Profile(name: "apple/prores-t6050-init.bin", soc: 0x6050, blocks: t6050Blocks)
    case 0x8132:
      return Profile(name: "apple/prores-t8132-init.bin", soc: 0x8132, blocks: t8132Blocks)
    case 0x8142:
      return Profile(name: "apple/prores-t8142-init.bin", soc: 0x8142, blocks: t8142Blocks)
    case 0x8152:
      return Profile(name: "apple/prores-t8152-init.bin", soc: 0x8152, blocks: t8152Blocks)
    default:
      return nil
    }
  }

  public static func name(forChipID chipID: UInt64, standalone: Bool = false) -> String? {
    standalone ? standaloneProfile(forChipID: chipID)?.name : profile(forChipID: chipID)?.name
  }

  public enum Failure: Error, Equatable, CustomStringConvertible {
    case malformed(String)
    case candidates(block: String, found: Int)
    case disagreement(block: String)

    public var description: String {
      switch self {
      case .malformed(let what): "malformed AppleProResHW image: \(what)"
      case .candidates(let block, let found):
        "\(block): expected one ProRes table, found \(found)"
      case .disagreement(let block): "\(block): ProRes die wrappers disagree"
      }
    }
  }

  struct Row: Hashable {
    let offset: UInt32
    let mask: UInt32
    let value: UInt32
  }

  /// The APRI container for `kernel` (an unwrapped kernel collection or a
  /// thin AppleProResHW image) for `chipID`, or nil when it has no matching
  /// ProRes engine. With `standalone`, the container for the chip's engine
  /// outside the SCODEC block.
  public static func extract(
    from kernel: Data, chipID: UInt64 = 0x6041, standalone: Bool = false
  ) throws -> Data? {
    guard
      let profile = standalone
        ? standaloneProfile(forChipID: chipID) : profile(forChipID: chipID)
    else { return nil }
    let bytes = [UInt8](kernel)
    guard let image = try appleProResHW(bytes) else { return nil }
    let figs = image.figs()
    var selected = [[Row]]()
    var selectors = 0
    var collectionBase: UInt64?
    for block in profile.blocks {
      if block.parts.isEmpty {
        selected.append([])
        continue
      }
      var combined = [Row]()
      var offsets = Set<UInt64>()
      var blockMissing = false
      for part in block.parts {
        let applied: Int
        let tables: [(UInt64, [Row])]
        if part.resolved {
          (applied, tables) = try resolved(
            image, part, figs, chipID: chipID, block: block.label, knownBase: collectionBase)
        } else {
          (applied, tables) = try candidates(
            image, part, figs, soc: profile.soc, knownBase: collectionBase)
        }
        selectors += applied
        if applied == 0 {
          blockMissing = true
          continue
        }
        guard tables.count == 1 else {
          throw Failure.candidates(block: block.label, found: tables.count)
        }
        let (base, rows) = tables[0]
        if collectionBase == nil { collectionBase = base }
        for row in rows {
          let shifted = UInt64(row.offset) + part.offsetShift
          guard shifted < block.offsetLimit, offsets.insert(shifted).inserted else {
            throw Failure.candidates(block: block.label, found: 0)
          }
          combined.append(Row(offset: UInt32(shifted), mask: row.mask, value: row.value))
        }
      }
      if !blockMissing { selected.append(combined) }
    }
    if selectors == 0 { return nil }
    guard selected.count == profile.blocks.count else {
      let missing = profile.blocks.count - selected.count
      throw Failure.malformed("\(missing) ProRes block(s) without a selector")
    }
    return container(selected, profile: profile)
  }

  static func container(_ tables: [[Row]], profile: Profile) -> Data {
    var out = Data("APRI".utf8)
    func put(_ value: UInt32) {
      withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
    }
    put(1)
    put(profile.soc)
    put(UInt32(profile.blocks.count))
    for (block, rows) in zip(profile.blocks, tables) {
      put(block.identifier)
      put(UInt32(rows.count))
      for row in rows {
        put(row.offset)
        put(row.mask)
        put(row.value)
      }
    }
    return out
  }

  // MARK: - Mach-O

  struct Section {
    let index: Int
    let address: UInt64
    let size: UInt64
    let offset: Int
  }

  struct Symbol {
    let name: String
    let value: UInt64
    let section: Int
  }

  struct Image {
    let bytes: [UInt8]
    var filetype: UInt32 = 0
    var sections = [Section]()
    var symbols = [Symbol]()
    var filesetEntries = [(name: String, offset: Int)]()

    init(_ bytes: [UInt8], header: Int = 0, bias: Int = 0) throws {
      self.bytes = bytes
      guard try u32(bytes, header) == 0xFEED_FACF else {
        throw Failure.malformed("not a little-endian 64-bit Mach-O")
      }
      filetype = try u32(bytes, header + 12)
      let ncmds = try u32(bytes, header + 16)
      let commandsEnd = header + 32 + Int(try u32(bytes, header + 20))
      guard commandsEnd <= bytes.count else { throw Failure.malformed("truncated load commands") }
      var command = header + 32
      var symtab: (Int, Int, Int, Int)?
      for _ in 0..<ncmds {
        guard command + 8 <= commandsEnd else { throw Failure.malformed("truncated load command") }
        let cmd = try u32(bytes, command)
        let size = Int(try u32(bytes, command + 4))
        guard size >= 8, command + size <= commandsEnd else {
          throw Failure.malformed("invalid load command size")
        }
        switch cmd {
        case 0x19:  // LC_SEGMENT_64
          guard size >= 72 else { throw Failure.malformed("short segment command") }
          let count = Int(try u32(bytes, command + 64))
          guard 72 + count * 80 <= size else { throw Failure.malformed("short section table") }
          for number in 0..<count {
            let entry = command + 72 + number * 80
            sections.append(
              Section(
                index: sections.count + 1, address: try u64(bytes, entry + 32),
                size: try u64(bytes, entry + 40), offset: bias + Int(try u32(bytes, entry + 48))))
          }
        case 0x2:  // LC_SYMTAB
          guard size >= 24 else { throw Failure.malformed("short symbol table command") }
          symtab = (
            Int(try u32(bytes, command + 8)), Int(try u32(bytes, command + 12)),
            Int(try u32(bytes, command + 16)), Int(try u32(bytes, command + 20))
          )
        case 0x8000_0035:  // LC_FILESET_ENTRY
          guard size >= 32 else { throw Failure.malformed("short fileset entry") }
          let offset = try u64(bytes, command + 16)
          guard offset < UInt64(bytes.count) else {
            throw Failure.malformed("fileset entry outside input")
          }
          let name = try string(
            bytes, command + Int(try u32(bytes, command + 24)), end: command + size)
          filesetEntries.append((name, Int(offset)))
        default: break
        }
        command += size
      }
      if let (symoff, nsyms, stroff, strsize) = symtab {
        let symbolsStart = bias + symoff
        let stringsStart = bias + stroff
        let stringsEnd = stringsStart + strsize
        guard symbolsStart >= 0, nsyms <= (bytes.count - symbolsStart) / 16 else {
          throw Failure.malformed("symbol table outside the input")
        }
        guard stringsStart >= 0, stringsEnd <= bytes.count else {
          throw Failure.malformed("string table outside the input")
        }
        for index in 0..<nsyms {
          let entry = symbolsStart + index * 16
          let strx = Int(try u32(bytes, entry))
          // Skip debugger (stab) entries and unnamed symbols.
          if strx == 0 || strx >= strsize || bytes[entry + 4] & 0xE0 != 0 { continue }
          symbols.append(
            Symbol(
              name: try string(bytes, stringsStart + strx, end: stringsEnd),
              value: try u64(bytes, entry + 8), section: Int(bytes[entry + 5])))
        }
      }
    }

    /// The file offset of `size` bytes at `address`, inside one section.
    func fileOffset(_ address: UInt64, _ size: Int) -> Int? {
      for section in sections
      where section.address <= address && address - section.address <= section.size
        && UInt64(size) <= section.size - (address - section.address)
      {
        // A section can be larger than the input, so its distance can exceed Int.
        guard let distance = Int(exactly: address - section.address) else { return nil }
        let (offset, overflow) = section.offset.addingReportingOverflow(distance)
        return !overflow && offset >= 0 && offset <= bytes.count - size ? offset : nil
      }
      return nil
    }

    /// How long the function at `symbol` is: it ends at the next symbol in its
    /// section, or where the section does. Nil when it ends at or before its
    /// start. A section's end can lie past the address space, so the length
    /// is taken from the section's size and never from an end address.
    func length(of symbol: Symbol) -> UInt64? {
      let later = symbols.lazy.filter { $0.section == symbol.section && $0.value > symbol.value }
        .map(\.value).min()
      if let later { return later - symbol.value }
      guard let section = sections.first(where: { $0.index == symbol.section }) else { return nil }
      if symbol.value >= section.address {
        let distance = symbol.value - section.address
        return distance < section.size ? section.size - distance : nil
      }
      let (length, overflow) = section.size.addingReportingOverflow(section.address - symbol.value)
      return overflow ? nil : length
    }

    /// The `fig` entries by address: register offset, mask, value, getter.
    func figs() -> [UInt64: (offset: UInt64, mask: UInt64, value: UInt64, getter: Substring)] {
      var result = [UInt64: (offset: UInt64, mask: UInt64, value: UInt64, getter: Substring)]()
      var ambiguous = Set<UInt64>()
      for symbol in symbols {
        guard let fig = ProResInitFirmware.fig(symbol.name) else { continue }
        if let existing = result[symbol.value],
          existing.offset != fig.offset || existing.mask != fig.mask
            || existing.value != fig.value || existing.getter != fig.getter
        {
          ambiguous.insert(symbol.value)
        } else {
          result[symbol.value] = fig
        }
      }
      for address in ambiguous { result[address] = nil }
      return result
    }
  }

  /// `[_]fig_<offset hex>_<width>_<mask hex>_<value hex>_<getter>`.
  static func fig(_ name: String) -> (
    offset: UInt64, mask: UInt64, value: UInt64, getter: Substring
  )? {
    var rest = Substring(name)
    if rest.hasPrefix("_") { rest = rest.dropFirst() }
    guard rest.hasPrefix("fig_") else { return nil }
    let fields = rest.dropFirst(4).split(
      separator: "_", maxSplits: 4, omittingEmptySubsequences: false)
    guard fields.count == 5, fields[1].allSatisfy(\.isASCII), UInt64(fields[1]) != nil,
      let offset = UInt64(fields[0], radix: 16), let mask = UInt64(fields[2], radix: 16),
      let value = UInt64(fields[3], radix: 16), !fields[4].isEmpty,
      fields[0].allSatisfy(\.isHexDigit), fields[2].allSatisfy(\.isHexDigit),
      fields[3].allSatisfy(\.isHexDigit),
      fields[4].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") })
    else { return nil }
    return (offset, mask, value, fields[4])
  }

  /// `[_]tunableh_<family>_figs_<n><suffix>`.
  static func matches(_ name: String, family: String, suffix: String) -> Bool {
    var rest = Substring(name)
    if rest.hasPrefix("_") { rest = rest.dropFirst() }
    let prefix = "tunableh_" + family + "_figs_"
    guard rest.hasPrefix(prefix), rest.hasSuffix(suffix) else { return false }
    let number = rest.dropFirst(prefix.count).dropLast(suffix.count)
    return !number.isEmpty && number.allSatisfy { $0.isASCII && $0.isNumber }
  }

  static func appleProResHW(_ bytes: [UInt8]) throws -> Image? {
    let root = try Image(bytes)
    let entries = root.filesetEntries.filter { $0.name == filesetEntry }.map(\.offset)
    if root.filetype != 0xC && entries.isEmpty {
      // A thin image: only AppleProResHW itself has the ProRes selectors.
      return root.symbols.contains { matches($0.name, family: "prores", suffix: "_apply_to") }
        ? root : nil
    }
    guard !entries.isEmpty else { return nil }
    guard entries.count == 1 else {
      throw Failure.malformed("\(entries.count) AppleProResHW entries")
    }
    // Fileset entries keep either collection-wide or entry-relative offsets.
    let choices = [0, entries[0]].compactMap { bias -> Image? in
      guard let image = try? Image(bytes, header: entries[0], bias: bias),
        image.symbols.contains(where: { matches($0.name, family: "prores", suffix: ".figs") })
      else { return nil }
      return image
    }
    guard choices.count == 1 else { throw Failure.malformed("unresolved AppleProResHW entry") }
    return choices[0]
  }

  // MARK: - Selectors and tables

  /// Whether `code` holds a MOVZ of `immediate` (32- or 64-bit, any shift).
  static func movz(_ code: ArraySlice<UInt8>, _ immediate: UInt32) -> Bool {
    stride(from: code.startIndex, to: code.endIndex - 3, by: 4).contains { position in
      let instruction = word(code, position)
      guard instruction & 0x7F80_0000 == 0x5280_0000 else { return false }
      let shift = (instruction >> 21) & 3
      return UInt64((instruction >> 5) & 0xFFFF) << (shift * 16) == UInt64(immediate)
    }
  }

  private struct WalkState: Hashable {
    let pos: Int
    let cmpEq: Bool?
  }

  /// The addresses that ADRP + ADD (immediate) pairs form along paths
  /// reachable when the SoC matches `soc`.
  static func references(
    _ code: ArraySlice<UInt8>, at address: UInt64, soc: UInt32
  ) -> Set<UInt64> {
    var result = Set<UInt64>()
    var visited = Set<WalkState>()
    var stack: [(pos: Int, regs: [UInt32: UInt64], cmpEq: Bool?)] = [(0, [:], nil)]
    let limit = code.count
    var steps = 0
    while let (relPos, regs, cmpEq) = stack.popLast(), steps < limit * 4 {
      steps += 1
      guard relPos >= 0, relPos + 4 <= limit else { continue }
      guard visited.insert(WalkState(pos: relPos, cmpEq: cmpEq)).inserted else { continue }
      let ins = word(code, code.startIndex + relPos)
      if relPos + 8 <= limit, ins & 0x9F00_0000 == 0x9000_0000 {
        let second = word(code, code.startIndex + relPos + 4)
        if second & 0x7F00_0000 == 0x1100_0000, (second >> 5) & 0x1F == ins & 0x1F {
          let high: UInt32 = (ins >> 5) & 0x7FFFF
          let low: UInt32 = (ins >> 29) & 3
          let raw = Int64(high << 2 | low)
          let pages = (raw ^ 0x10_0000) - 0x10_0000
          let pc = address &+ UInt64(relPos)
          var immediate = UInt64((second >> 10) & 0xFFF)
          if second & (1 << 22) != 0 { immediate <<= 12 }
          result.insert((pc & ~0xFFF) &+ UInt64(bitPattern: pages << 12) &+ immediate)
        }
      }
      if ins & 0x7F80_0000 == 0x5280_0000 {  // MOVZ
        let rd = ins & 0x1F
        let shift = (ins >> 21) & 3
        var nextRegs = regs
        nextRegs[rd] = UInt64((ins >> 5) & 0xFFFF) << (shift * 16)
        stack.append((relPos + 4, nextRegs, cmpEq))
      } else if ins & 0x7F20_001F == 0x6B00_001F {  // CMP reg, reg (SUBS WZR/XZR)
        let rn = (ins >> 5) & 0x1F
        let rm = (ins >> 16) & 0x1F
        let newEq: Bool?
        if let value = regs[rn], regs[rm] == nil {
          newEq = value == UInt64(soc)
        } else if let value = regs[rm], regs[rn] == nil {
          newEq = value == UInt64(soc)
        } else {
          newEq = nil
        }
        stack.append((relPos + 4, regs, newEq))
      } else if ins & 0xFF00_0010 == 0x5400_0000 {  // B.cond
        let cond = ins & 0xF
        let raw19 = Int((ins >> 5) & 0x7FFFF)
        let imm19 = (raw19 & 0x40000) != 0 ? raw19 - 0x80000 : raw19
        let target = relPos + imm19 * 4
        if cond == 0, let eq = cmpEq {
          stack.append((eq ? target : relPos + 4, regs, nil))
        } else if cond == 1, let eq = cmpEq {
          stack.append((eq ? relPos + 4 : target, regs, nil))
        } else {
          stack.append((relPos + 4, regs, nil))
          stack.append((target, regs, nil))
        }
      } else if ins & 0xFC00_0000 == 0x1400_0000 {  // B
        let raw26 = Int(ins & 0x3FF_FFFF)
        let imm26 = (raw26 & 0x200_0000) != 0 ? raw26 - 0x400_0000 : raw26
        let target = relPos + imm26 * 4
        if target >= 0 && target < limit {
          stack.append((target, regs, nil))
        }
      } else if ins & 0xFFFF_F000 == 0xD65F_0000  // RET / RETAA / RETAB
        || ins & 0xFFE0_001F == 0x5520_001F  // RETAASPPC / RETABSPPC
      {
        continue
      } else if ins & 0x7E00_0000 == 0x3400_0000 {  // CBZ / CBNZ
        let raw19 = Int((ins >> 5) & 0x7FFFF)
        let imm19 = (raw19 & 0x40000) != 0 ? raw19 - 0x80000 : raw19
        stack.append((relPos + 4, regs, nil))
        stack.append((relPos + imm19 * 4, regs, nil))
      } else if ins & 0x7E00_0000 == 0x3600_0000 {  // TBZ / TBNZ
        let raw14 = Int((ins >> 5) & 0x3FFF)
        let imm14 = (raw14 & 0x2000) != 0 ? raw14 - 0x4000 : raw14
        stack.append((relPos + 4, regs, nil))
        stack.append((relPos + imm14 * 4, regs, nil))
      } else {
        // Any other flag-setting instruction (CMP imm, ADDS/SUBS/ANDS/TST)
        // invalidates the previous chip comparison.
        let top = ins & 0x3F00_0000
        let top7 = ins & 0x7F00_0000
        let nextEq: Bool? =
          (top == 0x2B00_0000 || top == 0x3100_0000
            || top7 == 0x6A00_0000 || top7 == 0x7200_0000) ? nil : cmpEq
        stack.append((relPos + 4, regs, nextEq))
      }
    }
    return result
  }

  static func callerTargets(_ image: Image, suffix: String) -> Set<UInt64> {
    var targets = Set<UInt64>()
    for function in image.symbols {
      var rest = Substring(function.name)
      if rest.hasPrefix("_") { rest = rest.dropFirst() }
      guard rest.hasPrefix("tunableh_"), rest.hasSuffix(suffix),
        let length = image.length(of: function), length <= UInt64(maximumFunctionBytes),
        let start = image.fileOffset(function.value, Int(length))
      else { continue }
      let code = image.bytes[start..<(start + Int(length))]
      for relPos in stride(from: 0, to: Int(length) - 3, by: 4) {
        let ins = word(code, start + relPos)
        guard ins & 0x7C00_0000 == 0x1400_0000 else { continue }  // B / BL
        let raw26 = Int64(ins & 0x3FF_FFFF)
        let imm26 = (raw26 & 0x200_0000) != 0 ? raw26 - 0x400_0000 : raw26
        targets.insert(function.value &+ UInt64(relPos) &+ UInt64(bitPattern: imm26 << 2))
      }
    }
    return targets
  }

  /// What the die wrappers may read from the chip context for a chip: the
  /// fields the image proves, by byte offset, and the functions that return
  /// the context. The chip ID is at offset 0. `_tunableh_init` stores its
  /// arguments x0...x7 at offsets 0...56. Another field is known only when
  /// the image has calls to it with the chip in x0 and every call that may be
  /// for the chip (its x0 is the chip or unknown) sets that argument to the
  /// same constant in the straight-line code before the call. A tail branch
  /// to it, or its address taken, leaves every other field unknown. Only a
  /// call to a tunableh device getter leaves the context in x0. The same
  /// proof as asahi_firmware/prores.py `_context`.
  struct Context {
    var fields: [UInt64: UInt64]
    var getters: Set<UInt64>
  }

  /// The code of a function, or nil when it is not a plausible one.
  static func functionCode(_ image: Image, _ symbol: Symbol) -> ArraySlice<UInt8>? {
    guard let length = image.length(of: symbol), length > 0,
      length <= UInt64(maximumFunctionBytes),
      let start = image.fileOffset(symbol.value, Int(length))
    else { return nil }
    return image.bytes[start..<(start + Int(length) / 4 * 4)]
  }

  static func words(_ code: ArraySlice<UInt8>) -> [UInt32] {
    stride(from: code.startIndex, to: code.endIndex - 3, by: 4).map { word(code, $0) }
  }

  /// The target of a direct branch at `pos` (B, BL, B.cond, CBZ/CBNZ,
  /// TBZ/TBNZ), else nil.
  static func branchTarget(_ ins: UInt32, _ pos: Int) -> Int? {
    if ins & 0x7C00_0000 == 0x1400_0000 {  // B / BL
      return pos + ((Int(ins & 0x3FF_FFFF) ^ 0x200_0000) - 0x200_0000) * 4
    }
    if ins & 0xFF00_0010 == 0x5400_0000 || ins & 0x7E00_0000 == 0x3400_0000 {  // B.cond, CBZ/CBNZ
      return pos + ((Int((ins >> 5) & 0x7FFFF) ^ 0x40000) - 0x40000) * 4
    }
    if ins & 0x7E00_0000 == 0x3600_0000 {  // TBZ / TBNZ
      return pos + ((Int((ins >> 5) & 0x3FFF) ^ 0x2000) - 0x2000) * 4
    }
    return nil
  }

  static func isLoadStore(_ ins: UInt32) -> Bool { ins & 0x0A00_0000 == 0x0800_0000 }

  /// The registers `ins` may write, conservatively: its destination, and for
  /// loads and stores a write-back base, and for loads both target registers.
  static func written(_ ins: UInt32) -> Set<UInt32> {
    guard isLoadStore(ins) else { return [ins & 0x1F] }
    var registers: Set<UInt32> = [(ins >> 5) & 0x1F]
    if ins & (1 << 22) != 0 { registers.formUnion([ins & 0x1F, (ins >> 10) & 0x1F]) }
    return registers
  }

  /// True when the code stores x0...x7, unchanged, in order, at byte offsets
  /// 0...56 of one base register in straight-line code, and touches nothing
  /// else below offset 64 through that base before the base is written again.
  static func storesArguments(_ code: [UInt32]) -> Bool {
    let expected = (0..<4).map { [$0 * 16, 2 * $0, 2 * $0 + 1] }
    for (start, first) in code.enumerated() where first & 0xFFC0_0000 == 0xA900_0000 {
      let base = (first >> 5) & 0x1F
      var seen: [[Int]]? = []
      var last = start
      for index in start..<code.count {
        let ins = code[index]
        if branchTarget(ins, 0) != nil || ins & 0xFE00_0000 == 0xD600_0000 { break }
        if isLoadStore(ins) && (ins >> 5) & 0x1F == base {
          if ins & 0xFFC0_0000 == 0xA900_0000 {  // STP Xt, Xt2, [Xn, #imm]
            seen?.append(
              [
                ((Int((ins >> 15) & 0x7F) ^ 0x40) - 0x40) * 8, Int(ins & 0x1F),
                Int((ins >> 10) & 0x1F),
              ])
            last = index
          } else if !(ins & 0xFFC0_0000 == 0xF900_0000 && ((ins >> 10) & 0xFFF) * 8 >= 64) {
            seen = nil  // any other access through the base
            break
          }
        } else if written(ins).contains(base) {
          break  // what follows goes through another address
        }
      }
      guard let seen, seen.sorted(by: { $0.lexicographicallyPrecedes($1) }) == expected else {
        continue
      }
      // No argument register may change before its store.
      let changed = code[..<last].contains { ins in
        !(isLoadStore(ins) && ins & (1 << 22) == 0) && written(ins).contains { $0 < 8 }
      }
      if !changed { return true }
    }
    return false
  }

  static func context(_ image: Image, chipID: UInt64) -> Context {
    var result = Context(fields: [0: chipID], getters: [])
    for symbol in image.symbols {
      var name = Substring(symbol.name)
      if name.hasPrefix("_") { name = name.dropFirst() }
      if name == "tunableh_device" || name == "tunableh_chip_family_device" {
        result.getters.insert(symbol.value)
      }
    }
    let inits = image.symbols.filter { $0.name == "_tunableh_init" || $0.name == "tunableh_init" }
    guard inits.count == 1, let initCode = functionCode(image, inits[0]),
      storesArguments(words(initCode))
    else { return result }
    let initAddress = inits[0].value
    var calls = [[UInt32: UInt64?]]()
    var escapes = false
    for symbol in image.symbols {
      guard let bytes = functionCode(image, symbol) else { continue }
      let code = words(bytes)
      let labels = Set(code.enumerated().compactMap { branchTarget($1, $0 * 4) })
      var pages = [UInt32: UInt64]()
      for (index, ins) in code.enumerated() {
        let here = symbol.value &+ UInt64(index * 4)
        if ins & 0x9F00_0000 == 0x9000_0000 {  // ADRP
          let raw = Int64((ins >> 5) & 0x7FFFF) << 2 | Int64((ins >> 29) & 3)
          let pagesDelta = (raw ^ 0x10_0000) - 0x10_0000
          pages[ins & 0x1F] = (here & ~0xFFF) &+ UInt64(bitPattern: pagesDelta << 12)
        } else if ins & 0x7F80_0000 == 0x1100_0000, let page = pages[(ins >> 5) & 0x1F] {
          // ADD (immediate) on an ADRP page
          if page &+ UInt64((ins >> 10) & 0xFFF) == initAddress { escapes = true }
        } else if ins & 0x9F00_0000 == 0x1000_0000 {  // ADR
          let raw = Int64((ins >> 5) & 0x7FFFF) << 2 | Int64((ins >> 29) & 3)
          if here &+ UInt64(bitPattern: (raw ^ 0x10_0000) - 0x10_0000) == initAddress {
            escapes = true
          }
        }
        guard let target = branchTarget(ins, index * 4),
          symbol.value &+ UInt64(bitPattern: Int64(target)) == initAddress
        else { continue }
        guard ins & 0xFC00_0000 == 0x9400_0000 else {
          escapes = true  // a branch to init that is not a call
          continue
        }
        var args = [UInt32: UInt64?]()
        var back = index - 1
        while back >= 0 {
          let before = code[back]
          if branchTarget(before, back * 4) != nil
            || before & 0xFE00_0000 == 0xD600_0000  // branches to a register
            || before & 0xFFFF_FF3F == 0xD503_241F  // BTI: a branch target
          {
            break
          }
          let rd = before & 0x1F
          if before & 0x7F80_0000 == 0x5280_0000 && rd < 8 {  // MOVZ
            if !args.keys.contains(rd) {
              args[rd] = .some(UInt64((before >> 5) & 0xFFFF) << (UInt64((before >> 21) & 3) * 16))
            }
          } else if before & 0x7FFF_FFE0 == 0x2A1F_03E0 && rd < 8 {  // MOV Rd, ZR
            if !args.keys.contains(rd) { args[rd] = .some(0) }
          } else {
            for register in written(before) where register < 8 && !args.keys.contains(register) {
              args[register] = .some(nil)
            }
          }
          if labels.contains(back * 4) { break }
          back -= 1
        }
        calls.append(args)
      }
    }
    let mine = calls.filter { ($0[0] ?? nil) == chipID }
    let maybe = mine + calls.filter { ($0[0] ?? nil) == nil }
    guard !escapes, !mine.isEmpty else { return result }
    for register in UInt32(1)...7 {
      let values = maybe.map { $0[register] ?? nil }
      if let first = values[0], values.allSatisfy({ $0 == first }) {
        result.fields[UInt64(register) * 8] = first
      }
    }
    return result
  }

  /// A register's value in a die wrapper: a number, or what a device getter
  /// returned (the chip context the wrappers read).
  enum Value: Hashable {
    case number(UInt64)
    case context
  }

  /// The operands and width of the last CMP.
  struct Flags: Hashable {
    let first: UInt64
    let second: UInt64
    let width: UInt64
  }

  private struct EvaluationState: Hashable {
    let pos: Int
    let regs: [UInt32: Value]
    let flags: Flags?
  }

  private static func number(_ regs: [UInt32: Value], _ register: UInt32) -> UInt64? {
    if case .number(let value)? = regs[register] { return value }
    return nil
  }

  /// Runs a die wrapper for `chipID`. `context` is `context(_:chipID:)`: x0
  /// after a call to a device getter is the chip context, and a load from it
  /// gives a field the image proves; any other field, or x0 after another
  /// call, is unknown, so a compare on it is unresolved.
  /// Returns the address in x2 at the tail branch out of the function, or nil
  /// when the wrapper returns without one. A call made with a table in x2, a
  /// compare the wrapper cannot resolve or a branch to a register is an error.
  /// CBZ, CBNZ, TBZ and TBNZ on an unknown register follow both ways; paths
  /// that trap are dropped, and the paths left must agree. The same evaluation
  /// as asahi_firmware/prores.py `_evaluate`.
  static func evaluate(
    _ code: ArraySlice<UInt8>, at address: UInt64, chipID: UInt64, context: Context
  ) throws -> UInt64? {
    let unresolved = Failure.malformed("unresolved die wrapper")
    let limit = code.count
    var outcomes = Set<UInt64?>()
    var visited = Set<EvaluationState>()
    var stack = [EvaluationState(pos: 0, regs: [:], flags: nil)]
    var steps = 0
    while let start = stack.popLast() {
      var pos = start.pos
      var regs = start.regs
      var flags = start.flags
      path: while true {
        steps += 1
        guard steps <= limit * 4, pos >= 0, pos + 4 <= limit else { throw unresolved }
        guard visited.insert(EvaluationState(pos: pos, regs: regs, flags: flags)).inserted else {
          break path
        }
        let ins = word(code, code.startIndex + pos)
        let width: UInt64 = ins & 0x8000_0000 != 0 ? 64 : 32
        let ones: UInt64 = width == 64 ? UInt64.max : 0xFFFF_FFFF
        let rd = ins & 0x1F
        let rn = (ins >> 5) & 0x1F
        var next = pos + 4
        if ins & 0x7F80_0000 == 0x5280_0000 {  // MOVZ
          let shift = UInt64((ins >> 21) & 3) * 16
          regs[rd] = .number((UInt64((ins >> 5) & 0xFFFF) << shift) & ones)
        } else if ins & 0x7F80_0000 == 0x7280_0000 {  // MOVK
          let shift = UInt64((ins >> 21) & 3) * 16
          let old = number(regs, rd)
          regs[rd] = nil
          if let old {
            let value = (old & ~(UInt64(0xFFFF) << shift)) | (UInt64((ins >> 5) & 0xFFFF) << shift)
            regs[rd] = .number(value & ones)
          }
        } else if ins & 0x7FE0_FFE0 == 0x2A00_03E0 {  // MOV reg (ORR with XZR)
          let value = regs[(ins >> 16) & 0x1F]
          regs[rd] = nil
          if value == .context && width == 64 {
            regs[rd] = .context
          } else if case .number(let bits)? = value {
            regs[rd] = .number(bits & ones)
          }
        } else if ins & 0x9F00_0000 == 0x9000_0000 {  // ADRP
          let raw = Int64(((ins >> 5) & 0x7FFFF) << 2 | (ins >> 29) & 3)
          let pages = (raw ^ 0x10_0000) - 0x10_0000
          regs[rd] = .number(
            ((address &+ UInt64(pos)) & ~0xFFF) &+ UInt64(bitPattern: pages << 12))
        } else if ins & 0x7F80_0000 == 0x1100_0000 {  // ADD (immediate)
          let value = rn != 31 ? number(regs, rn) : nil
          var immediate = UInt64((ins >> 10) & 0xFFF)
          if ins & (1 << 22) != 0 { immediate <<= 12 }
          if rd != 31 {
            regs[rd] = nil
            if let value { regs[rd] = .number((value &+ immediate) & ones) }
          }
        } else if ins & 0xFFC0_0000 == 0xF940_0000 {  // LDR Xt, [Xn, #imm]
          let base = rn != 31 ? regs[rn] : nil
          regs[rd] = nil
          if base == .context, let field = context.fields[UInt64((ins >> 10) & 0xFFF) * 8] {
            regs[rd] = .number(field)
          }
        } else if ins & 0x7F20_FC1F == 0x6B00_001F {  // CMP reg, reg (no shift)
          let rm = (ins >> 16) & 0x1F
          let first = rn != 31 ? number(regs, rn) : 0
          let second = rm != 31 ? number(regs, rm) : 0
          flags = nil
          if let first, let second {
            flags = Flags(first: first & ones, second: second & ones, width: width)
          }
        } else if ins & 0x7F80_001F == 0x7100_001F {  // CMP imm
          let first = rn != 31 ? number(regs, rn) : nil
          var immediate = UInt64((ins >> 10) & 0xFFF)
          if ins & (1 << 22) != 0 { immediate <<= 12 }
          flags = nil
          if let first { flags = Flags(first: first & ones, second: immediate, width: width) }
        } else if ins & 0xFF00_0010 == 0x5400_0000 {  // B.cond
          guard let taken = condition(ins & 0xF, flags) else { throw unresolved }
          if taken {
            let raw19 = Int((ins >> 5) & 0x7FFFF)
            next = pos + ((raw19 ^ 0x40000) - 0x40000) * 4
          }
        } else if ins & 0x7E00_0000 == 0x3400_0000 {  // CBZ / CBNZ
          let raw19 = Int((ins >> 5) & 0x7FFFF)
          let target = pos + ((raw19 ^ 0x40000) - 0x40000) * 4
          if let value = number(regs, rd) {
            if (value & ones == 0) != (ins & (1 << 24) != 0) { next = target }
          } else {
            stack.append(EvaluationState(pos: target, regs: regs, flags: flags))
          }
        } else if ins & 0x7E00_0000 == 0x3600_0000 {  // TBZ / TBNZ
          let raw14 = Int((ins >> 5) & 0x3FFF)
          let target = pos + ((raw14 ^ 0x2000) - 0x2000) * 4
          let bit = UInt64((ins >> 31) << 5 | (ins >> 19) & 0x1F)
          if let value = number(regs, rd) {
            if ((value >> bit) & 1 != 0) == (ins & (1 << 24) != 0) { next = target }
          } else {
            stack.append(EvaluationState(pos: target, regs: regs, flags: flags))
          }
        } else if ins & 0xFC00_0000 == 0x1400_0000 {  // B
          let raw26 = Int(ins & 0x3FF_FFFF)
          let target = pos + ((raw26 ^ 0x200_0000) - 0x200_0000) * 4
          if target < 0 || target >= limit {
            // The tail call to the apply helper, with the table in x2.
            guard let value = number(regs, 2) else { throw unresolved }
            outcomes.insert(value)
            break path
          }
          next = target
        } else if ins & 0xFC00_0000 == 0x9400_0000 {  // BL: a device getter returns the context
          // A table applied by a call: the wrapper picks more than one.
          if number(regs, 2) != nil { throw unresolved }
          regs = regs.filter { 19...29 ~= $0.key }
          if let target = branchTarget(ins, pos),
            context.getters.contains(address &+ UInt64(bitPattern: Int64(target)))
          {
            regs[0] = .context
          }
          flags = nil
        } else if ins & 0xFFFF_F000 == 0xD65F_0000  // RET / RETAA / RETAB
          || ins & 0xFFE0_001F == 0x5520_001F  // RETAASPPC / RETABSPPC
        {
          outcomes.insert(nil)
          break path
        } else if ins & 0xFFE0_001F == 0xD420_0000 || ins & 0xFFFF_0000 == 0 {  // BRK / UDF
          break path
        } else if ins & 0xFE00_0000 == 0xD600_0000 {  // other branches to a register
          throw unresolved
        } else if ins & 0xFFFF_F01F == 0xD503_201F {
          // Hints (BTI, PAC*SP, AUT*SP, NOP) change no register.
        } else {
          // Anything else may write its destination registers and the flags.
          regs[rd] = nil
          if ins & 0x0A00_0000 == 0x0800_0000 {  // loads and stores
            regs[rn] = nil
            regs[(ins >> 10) & 0x1F] = nil
          }
          flags = nil
        }
        pos = next
      }
    }
    guard outcomes.count == 1, let outcome = outcomes.first else { throw unresolved }
    return outcome
  }

  /// Whether B.cond is taken after CMP `flags`, or nil when unknown.
  static func condition(_ cond: UInt32, _ flags: Flags?) -> Bool? {
    if cond >= 14 { return true }
    guard let flags else { return nil }
    let top: UInt64 = 1 << (flags.width - 1)
    let mask: UInt64 = flags.width == 64 ? UInt64.max : (1 << flags.width) - 1
    let result = (flags.first &- flags.second) & mask
    let n = result & top != 0
    let z = result == 0
    let c = flags.first >= flags.second
    let v = (flags.first ^ flags.second) & (flags.first ^ result) & top != 0
    let taken = [z, c, n, v, c && !z, n == v, n == v && !z][Int(cond >> 1)]
    return cond & 1 == 0 ? taken : !taken
  }

  /// How many die wrappers named by the part's caller suffix apply to
  /// `chipID`, and the table they pick, decoded. Only wrappers that hold the
  /// chip ID as an immediate are run: one that covers the chip by a range
  /// compare alone is skipped, not counted as disagreeing.
  static func resolved(
    _ image: Image, _ part: Part,
    _ figs: [UInt64: (offset: UInt64, mask: UInt64, value: UInt64, getter: Substring)],
    chipID: UInt64, block: String, knownBase: UInt64? = nil
  ) throws -> (selectors: Int, tables: [(base: UInt64, rows: [Row])]) {
    var tables = [UInt64: Symbol]()
    for symbol in image.symbols where matches(symbol.name, family: part.family, suffix: ".figs") {
      tables[symbol.value] = symbol
    }
    guard let suffix = part.callerSuffix, let chip = UInt32(exactly: chipID) else {
      return (0, [])
    }
    var applied = 0
    var chosen = Set<UInt64>()
    let context = context(image, chipID: chipID)
    for function in image.symbols {
      var rest = Substring(function.name)
      if rest.hasPrefix("_") { rest = rest.dropFirst() }
      guard rest.hasPrefix("tunableh_"), rest.hasSuffix(suffix),
        let length = image.length(of: function), length <= UInt64(maximumFunctionBytes),
        let start = image.fileOffset(function.value, Int(length))
      else { continue }
      let code = image.bytes[start..<(start + Int(length))]
      guard movz(code, chip),
        let target = try evaluate(code, at: function.value, chipID: chipID, context: context)
      else { continue }
      applied += 1
      chosen.insert(target)
    }
    guard chosen.count <= 1 else { throw Failure.disagreement(block: block) }
    var found = [(base: UInt64, rows: [Row])]()
    for address in chosen {
      guard let table = tables[address],
        let decoded = decode(image, table: table, part, figs, knownBase: knownBase)
      else { continue }
      found.append(decoded)
    }
    return (applied, found)
  }

  static func decode(
    _ image: Image, table: Symbol, _ part: Part,
    _ figs: [UInt64: (offset: UInt64, mask: UInt64, value: UInt64, getter: Substring)],
    knownBase: UInt64? = nil
  ) -> (base: UInt64, rows: [Row])? {
    guard let start = image.fileOffset(table.value, (part.count + 1) * 8) else { return nil }
    // Collection-relative pointers: the low 32 bits of each 64-bit slot.
    let pointers = (0...part.count).map { UInt64(word(image.bytes[...], start + $0 * 8)) }
    let bases: [UInt64] = knownBase.map { [$0] } ?? figs.keys.map { $0 &- pointers[0] }
    var decoded = [[Row]: UInt64]()
    for base in bases {
      guard figs[base &+ pointers[part.count]] == nil else { continue }
      var rows = [Row]()
      var offsets = Set<UInt64>()
      for pointer in pointers.prefix(part.count) {
        guard let fig = figs[base &+ pointer], fig.getter == "null", fig.offset & 3 == 0,
          fig.offset < part.offsetLimit, fig.mask != 0, fig.mask <= 0xFFFF_FFFF,
          fig.value & ~fig.mask == 0, offsets.insert(fig.offset).inserted
        else { break }
        rows.append(
          Row(offset: UInt32(fig.offset), mask: UInt32(fig.mask), value: UInt32(fig.value)))
      }
      if rows.count == part.count { decoded[rows] = base }
    }
    guard decoded.count == 1, let first = decoded.first else { return nil }
    return (first.value, first.key)
  }

  /// How many selectors for `soc` the family has, and the distinct tables they
  /// select that decode cleanly.
  static func candidates(
    _ image: Image, _ part: Part,
    _ figs: [UInt64: (offset: UInt64, mask: UInt64, value: UInt64, getter: Substring)],
    soc: UInt32 = Self.soc, knownBase: UInt64? = nil
  ) throws -> (selectors: Int, tables: [(base: UInt64, rows: [Row])]) {
    var tables = [UInt64: Symbol]()
    for symbol in image.symbols where matches(symbol.name, family: part.family, suffix: ".figs") {
      tables[symbol.value] = symbol
    }
    let allowed = part.callerSuffix.map { callerTargets(image, suffix: $0) }
    var selectors = 0
    var found = [UInt64: (base: UInt64, rows: [Row])]()
    for function in image.symbols
    where matches(function.name, family: part.family, suffix: "_apply_to") {
      if let allowed, !allowed.contains(function.value) { continue }
      guard let length = image.length(of: function), length <= UInt64(maximumFunctionBytes),
        let start = image.fileOffset(function.value, Int(length))
      else { continue }
      let code = image.bytes[start..<(start + Int(length))]
      guard movz(code, soc) else { continue }
      selectors += 1
      for address in references(code, at: function.value, soc: soc) {
        guard let table = tables[address], found[address] == nil,
          let decoded = decode(image, table: table, part, figs, knownBase: knownBase)
        else { continue }
        found[address] = decoded
      }
    }
    return (selectors, Array(found.values))
  }
}

private func u32(_ bytes: [UInt8], _ offset: Int) throws -> UInt32 {
  guard offset >= 0, offset <= bytes.count - 4 else {
    throw ProResInitFirmware.Failure.malformed("truncated structure")
  }
  return word(bytes[...], offset)
}

private func u64(_ bytes: [UInt8], _ offset: Int) throws -> UInt64 {
  UInt64(try u32(bytes, offset)) | UInt64(try u32(bytes, offset + 4)) << 32
}

private func word(_ bytes: ArraySlice<UInt8>, _ offset: Int) -> UInt32 {
  UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16
    | UInt32(bytes[offset + 3]) << 24
}

private func string(_ bytes: [UInt8], _ offset: Int, end: Int) throws -> String {
  guard offset >= 0, offset < end, end <= bytes.count,
    let stop = bytes[offset..<end].firstIndex(of: 0),
    let text = String(validating: bytes[offset..<stop], as: UTF8.self)
  else { throw ProResInitFirmware.Failure.malformed("invalid string") }
  return text
}
