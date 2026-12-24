import Foundation
import XCTest

@testable import AuroraFirmware

/// Synthetic AppleProResHW-shaped images, built from scratch: made-up rows,
/// made-up addresses and a few hand-assembled instructions. Nothing here
/// comes from macOS.
final class ProResInitFirmwareTests: XCTestCase {
  struct Table {
    var family: String
    var number: Int
    var rows: [(offset: UInt32, mask: UInt32, value: UInt32)]
    var underscore = true
  }

  struct Selector {
    var family: String
    var number: Int
    var soc: UInt32 = 0x6041
    var table: Int  // index into the image's tables
    var otherSoc: UInt32? = nil
    var otherTable: Int? = nil
  }

  static let base: UInt64 = 0xFFFF_FE00_0700_0000
  static let textAddress = base + 0x4000
  /// With die wrappers, text starts with the device getter they call, then
  /// `_tunableh_init` (x0...x7 stored at offsets 0...56 of x8), then its callers.
  static let getterAddress = textAddress
  static let initAddress = textAddress + 4
  static let constAddress = base + 0x8000

  static func rows(_ count: Int, seed: UInt32) -> [(offset: UInt32, mask: UInt32, value: UInt32)] {
    (0..<UInt32(count)).map { (index: UInt32) -> (offset: UInt32, mask: UInt32, value: UInt32) in
      let shift: UInt32 = index % 4 * 8
      let byte: UInt32 = (seed + index) % 0xFF
      return (offset: index * 4 + 0x100, mask: UInt32(0xFF) << shift, value: byte << shift)
    }
  }

  static func standard(seed: UInt32 = 1) -> [Table] {
    [
      Table(family: "scodec_sys", number: 3, rows: rows(82, seed: seed)),
      Table(family: "prores", number: 5, rows: rows(80, seed: seed + 7), underscore: false),
      Table(family: "af_scodecaxi2af", number: 9, rows: rows(62, seed: seed + 13)),
    ]
  }

  static let standardSelectors = [
    Selector(family: "scodec_sys", number: 3, table: 0),
    Selector(family: "prores", number: 5, table: 1),
    Selector(family: "af_scodecaxi2af", number: 9, table: 2),
  ]

  private static func put32(_ data: inout Data, _ value: UInt32) {
    withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
  }

  private static func put64(_ data: inout Data, _ value: UInt64) {
    withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
  }

  private static func name16(_ text: String) -> Data {
    Data(text.utf8) + Data(count: 16 - text.utf8.count)
  }

  /// A thin kext image whose file offsets start at `origin`.
  static func image(
    _ tables: [Table], _ selectors: [Selector], origin: Int = 0, fileType: UInt32 = 0xB,
    callers: [(name: String, selector: Int)] = [],
    wrappers: [(name: String, build: (UInt64, [UInt64]) -> Data)] = [],
    inits: [(chip: UInt32?, field: UInt32)] = [],
    extra: [(name: String, build: (UInt64) -> Data)] = []
  ) -> Data {
    // __text: one selector function per entry: MOVZ, ADRP + ADD, RET.
    var text = Data()
    var symbols = [(name: String, section: UInt8, value: UInt64)]()
    var tableAddresses = [UInt64]()
    var constData = Data()
    for table in tables {
      tableAddresses.append(constAddress + UInt64(constData.count))
      constData.append(Data(count: (table.rows.count + 1) * 8))
    }
    var figs = [(address: UInt64, row: (offset: UInt32, mask: UInt32, value: UInt32))]()
    var slots = Data()
    var gaps: UInt64 = 1
    for table in tables {
      var tableSlots = Data()
      for row in table.rows {
        // Pseudo-random gaps, so no shifted window of fig entries decodes.
        gaps = gaps &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        constData.append(Data(count: 8 * Int(gaps >> 61)))
        let address = constAddress + UInt64(constData.count)
        constData.append(Data(count: 8))
        figs.append((address, row))
        put64(&tableSlots, address - base)
      }
      put64(&tableSlots, 0)  // the end: no fig entry at the collection base
      slots.append(tableSlots)
    }
    constData.replaceSubrange(0..<slots.count, with: slots)
    for (index, table) in tables.enumerated() {
      symbols.append(
        (
          (table.underscore ? "_" : "") + "tunableh_\(table.family)_figs_\(table.number).figs", 2,
          tableAddresses[index]
        ))
    }
    for fig in figs {
      let name = String(
        format: "_fig_%x_32_%x_%x_null", fig.row.offset, fig.row.mask, fig.row.value)
      symbols.append((name, 2, fig.address))
    }
    if !wrappers.isEmpty {
      symbols.append(("_tunableh_chip_family_device", 1, getterAddress))
      put32(&text, 0xD65F_03C0)  // RET
      symbols.append(("_tunableh_init", 1, initAddress))
      for k in UInt32(0)..<4 {  // STP x(2k), x(2k+1), [x8, #16k]
        put32(&text, 0xA900_0100 | (2 * k) << 15 | (2 * k + 1) << 10 | 2 * k)
      }
      put32(&text, 0xD65F_03C0)
      // `inits`: one _tunableh_init call per entry, setting the context's
      // field at offset 8 for that chip; a nil chip passes x0 from a register.
      for (index, call) in inits.enumerated() {
        let pc = textAddress + UInt64(text.count)
        symbols.append(("_set_tunables_\(index)", 1, pc))
        if let chip = call.chip {
          put32(&text, 0x5280_0000 | chip << 5)  // MOVZ w0, #chip
        } else {
          put32(&text, 0xAA13_03E0)  // MOV x0, x19
        }
        put32(&text, 0xD280_0001 | call.field << 5)  // MOVZ x1, #field
        let delta = Int64(bitPattern: initAddress &- (pc + 8)) >> 2
        put32(&text, 0x9400_0000 | (UInt32(truncatingIfNeeded: delta) & 0x3FF_FFFF))  // BL init
        put32(&text, 0xD65F_03C0)
      }
      for function in extra {
        let pc = textAddress + UInt64(text.count)
        symbols.append((function.name, 1, pc))
        text.append(function.build(pc))
      }
    }
    var selectorAddresses = [UInt64]()
    for selector in selectors {
      let pc = textAddress + UInt64(text.count)
      selectorAddresses.append(pc)
      symbols.append(("_tunableh_\(selector.family)_figs_\(selector.number)_apply_to", 1, pc))
      if let otherSoc = selector.otherSoc, let otherTable = selector.otherTable {
        let tgtA = tableAddresses[selector.table]
        let tgtB = tableAddresses[otherTable]
        let pagesB = Int64(bitPattern: (tgtB & ~0xFFF) &- ((pc + 24) & ~0xFFF)) >> 12
        let pagesA = Int64(bitPattern: (tgtA & ~0xFFF) &- ((pc + 40) & ~0xFFF)) >> 12
        put32(&text, 0x5280_0009 | (selector.soc & 0xFFFF) << 5)
        put32(&text, 0x6B09_011F)
        put32(&text, 0x5400_0100)
        put32(&text, 0x5280_0009 | (otherSoc & 0xFFFF) << 5)
        put32(&text, 0x6B09_011F)
        put32(&text, 0x5400_0081)
        put32(
          &text,
          0x9000_0008 | UInt32(truncatingIfNeeded: pagesB & 3) << 29
            | UInt32(truncatingIfNeeded: (pagesB >> 2) & 0x7FFFF) << 5)
        put32(&text, 0x9100_0108 | UInt32(tgtB & 0xFFF) << 10)
        put32(&text, 0xD65F_03C0)
        put32(&text, 0x5520_001F)
        put32(
          &text,
          0x9000_0008 | UInt32(truncatingIfNeeded: pagesA & 3) << 29
            | UInt32(truncatingIfNeeded: (pagesA >> 2) & 0x7FFFF) << 5)
        put32(&text, 0x9100_0108 | UInt32(tgtA & 0xFFF) << 10)
        put32(&text, 0xD65F_03C0)
      } else {
        let target = tableAddresses[selector.table]
        let pages = Int64(bitPattern: (target & ~0xFFF) &- ((pc + 4) & ~0xFFF)) >> 12
        let adrp = 0x9000_0008 | UInt32(pages & 3) << 29 | UInt32((pages >> 2) & 0x7FFFF) << 5
        put32(&text, 0x5280_0000 | (selector.soc & 0xFFFF) << 5)
        put32(&text, adrp)
        put32(&text, 0x9100_0108 | UInt32(target & 0xFFF) << 10)
        put32(&text, 0xD65F_03C0)
      }
    }
    for caller in callers {
      let pc = textAddress + UInt64(text.count)
      symbols.append((caller.name, 1, pc))
      let delta = Int64(bitPattern: selectorAddresses[caller.selector] &- pc) >> 2
      put32(&text, 0x1400_0000 | (UInt32(truncatingIfNeeded: delta) & 0x3FF_FFFF))
    }
    for wrapper in wrappers {
      let pc = textAddress + UInt64(text.count)
      symbols.append((wrapper.name, 1, pc))
      text.append(wrapper.build(pc, tableAddresses))
    }
    if text.isEmpty { put32(&text, 0xD65F_03C0) }

    // Strings and nlist entries.
    var strings = Data([0])
    var nlist = Data()
    for symbol in symbols {
      put32(&nlist, UInt32(strings.count))
      nlist.append(contentsOf: [0x0E, symbol.section, 0, 0])
      put64(&nlist, symbol.value)
      strings.append(Data(symbol.name.utf8) + Data([0]))
    }
    let textOffset = origin + 0x1000
    let constOffset = origin + 0x2000
    let symbolOffset = constOffset + ((constData.count + 0xFFF) & ~0xFFF)
    let stringOffset = symbolOffset + nlist.count

    func segment(_ name: String, _ section: String, _ address: UInt64, _ bytes: Data, _ offset: Int)
      -> Data
    {
      var command = Data()
      put32(&command, 0x19)
      put32(&command, 72 + 80)
      command.append(name16(name))
      put64(&command, address)
      put64(&command, UInt64(bytes.count))
      put64(&command, UInt64(offset))
      put64(&command, UInt64(bytes.count))
      put32(&command, 5)
      put32(&command, 5)
      put32(&command, 1)
      put32(&command, 0)
      command.append(name16(section))
      command.append(name16(name))
      put64(&command, address)
      put64(&command, UInt64(bytes.count))
      put32(&command, UInt32(offset))
      command.append(Data(count: 28))
      return command
    }
    var commands =
      segment("__TEXT_EXEC", "__text", textAddress, text, textOffset)
      + segment("__DATA_CONST", "__const", constAddress, constData, constOffset)
    put32(&commands, 2)
    put32(&commands, 24)
    put32(&commands, UInt32(symbolOffset))
    put32(&commands, UInt32(symbols.count))
    put32(&commands, UInt32(stringOffset))
    put32(&commands, UInt32(strings.count))

    var out = Data()
    for value: UInt32 in [0xFEED_FACF, 0x0100_000C, 0, fileType, 3, UInt32(commands.count), 0, 0] {
      put32(&out, value)
    }
    out.append(commands)
    out.append(Data(count: 0x1000 - out.count))
    out.append(text)
    out.append(Data(count: 0x1000 - text.count))
    out.append(constData)
    out.append(Data(count: symbolOffset - origin - out.count))
    out.append(nlist)
    out.append(strings)
    return out
  }

  typealias Route = (chip: UInt32, table: Int?)

  static func adrp(_ rd: UInt32, pc: UInt64, target: UInt64) -> UInt32 {
    let pages = Int64(bitPattern: (target & ~0xFFF) &- (pc & ~0xFFF)) >> 12
    return 0x9000_0000 | UInt32(truncatingIfNeeded: pages & 3) << 29
      | UInt32(truncatingIfNeeded: (pages >> 2) & 0x7FFFF) << 5 | rd
  }

  /// A die wrapper (asahi_firmware's tests build the same one): the chip ID
  /// from the context a call returns, a signed compare against `pivot` (B.LE
  /// to the `low` routes, else the `high` routes), a zero check of the
  /// context's next field, then the table in x2 and a tail branch out past a
  /// pointer-authentication check. A route's table is nil for a return; a chip
  /// with its low 12 bits clear is compared as an immediate.
  static func treeWrapper(
    pc: UInt64, addresses: [UInt64], pivot: UInt32, low: [Route], high: [Route]
  ) -> Data {
    enum Item {
      case word(UInt32)
      case call
      case out
      case branch(String)
      case condition(UInt32, String)
      case cbnz(String)
      case adrp(Int)
      case add(Int)
    }
    var program: [Item] = [
      .call, .word(0x5280_0009 | pivot << 5),  // BL; MOVZ w9, #pivot
      .word(0xF940_0008),  // LDR x8, [x0]
      .word(0xEB09_011F),  // CMP x8, x9
      .condition(0xD, "low"),  // B.LE low
    ]
    var labels = [String: Int]()
    for (side, routes) in [("high", high), ("low", low)] {
      labels[side] = program.count
      for route in routes {
        if route.chip & 0xFFF != 0 {
          program += [.word(0x5280_0009 | route.chip << 5), .word(0xEB09_011F)]
        } else {
          program.append(.word(0xF140_011F | (route.chip >> 12) << 10))  // CMP x8, #imm, LSL #12
        }
        program.append(.condition(0x0, route.table.map { "t\($0)" } ?? "ret"))  // B.EQ
      }
      program.append(.branch("ret"))
    }
    for index in Set((low + high).compactMap { $0.table }).sorted() {
      labels["t\(index)"] = program.count
      program += [.word(0xF940_0408), .cbnz("ret"), .adrp(index), .add(index), .branch("tail")]
    }
    labels["tail"] = program.count
    // EOR x16, x30, x30, LSL #1; TBZ x16, #62, +8; BRK #1; B out of the function.
    program += [.word(0xCA1E_07D0), .word(0xB6F0_0050), .word(0xD420_0020), .out]
    labels["ret"] = program.count
    program.append(.word(0xD65F_0FFF))  // RETAB
    var out = Data()
    for (position, item) in program.enumerated() {
      let here = pc + UInt64(position * 4)
      func delta(_ label: String) -> UInt32 {
        UInt32(truncatingIfNeeded: labels[label, default: 0] - position)
      }
      let word: UInt32
      switch item {
      case .word(let value): word = value
      case .call:
        let delta = Int64(bitPattern: getterAddress &- here) >> 2
        word = 0x9400_0000 | (UInt32(truncatingIfNeeded: delta) & 0x3FF_FFFF)
      case .out: word = 0x1400_0000 | 0x4000
      case .branch(let label): word = 0x1400_0000 | (delta(label) & 0x3FF_FFFF)
      case .condition(let cond, let label):
        word = 0x5400_0000 | (delta(label) & 0x7FFFF) << 5 | cond
      case .cbnz(let label): word = 0xB500_0008 | (delta(label) & 0x7FFFF) << 5
      case .adrp(let index): word = adrp(2, pc: here, target: addresses[index])
      case .add(let index): word = 0x9100_0042 | UInt32(addresses[index] & 0xFFF) << 10
      }
      put32(&out, word)
    }
    return out
  }

  /// A kernel collection holding `entry` as `name`, at file offset 0x4000.
  static func collection(_ entry: Data, name: String = "com.apple.driver.AppleProResHW") -> Data {
    var command = Data()
    let identifier = Data(name.utf8) + Data([0])
    let size = (32 + identifier.count + 7) & ~7
    put32(&command, 0x8000_0035)
    put32(&command, UInt32(size))
    put64(&command, base)
    put64(&command, 0x4000)
    put32(&command, 32)
    put32(&command, 0)
    command.append(identifier)
    command.append(Data(count: size - command.count))
    var out = Data()
    for value: UInt32 in [0xFEED_FACF, 0x0100_000C, 0, 0xC, 1, UInt32(command.count), 0, 0] {
      put32(&out, value)
    }
    out.append(command)
    out.append(Data(count: 0x4000 - out.count))
    out.append(entry)
    return out
  }

  static func expected(_ tables: [Table]) -> Data {
    var out = Data("APRI".utf8)
    for value: UInt32 in [1, 0x6041, 3] { put32(&out, value) }
    for (index, table) in tables.enumerated() {
      put32(&out, UInt32(index + 1))
      put32(&out, UInt32(table.rows.count))
      for row in table.rows {
        put32(&out, row.offset)
        put32(&out, row.mask)
        put32(&out, row.value)
      }
    }
    return out
  }

  func testThinImage() throws {
    let tables = Self.standard()
    let rows = try ProResInitFirmware.extract(from: Self.image(tables, Self.standardSelectors))
    XCTAssertEqual(rows, Self.expected(tables))
    XCTAssertEqual(rows?.count, 2728)
  }

  func testKernelCollectionEntry() throws {
    let tables = Self.standard(seed: 40)
    let entry = Self.image(tables, Self.standardSelectors, origin: 0x4000)
    let rows = try ProResInitFirmware.extract(from: Self.collection(entry.dropFirst(0)))
    XCTAssertEqual(rows, Self.expected(tables))
  }

  func testCollectionWithoutTheKext() throws {
    let entry = Self.image(Self.standard(), Self.standardSelectors, origin: 0x4000)
    XCTAssertNil(
      try ProResInitFirmware.extract(from: Self.collection(entry, name: "com.apple.driver.Other")))
  }

  func testNoT6041Selector() throws {
    let selectors = Self.standardSelectors.map {
      var other = $0
      other.soc = 0x8140
      return other
    }
    XCTAssertNil(try ProResInitFirmware.extract(from: Self.image(Self.standard(), selectors)))
  }

  func testOtherSelectorsAreIgnored() throws {
    // A second table per family, selected only for another SoC.
    let tables =
      Self.standard()
      + Self.standard(seed: 90).map {
        var other = $0
        other.number += 20
        return other
      }
    let selectors =
      Self.standardSelectors
      + (0..<3).map {
        Selector(family: tables[$0 + 3].family, number: 30, soc: 0x8112, table: $0 + 3)
      }
    let rows = try ProResInitFirmware.extract(from: Self.image(tables, selectors))
    XCTAssertEqual(rows, Self.expected(Array(tables.prefix(3))))
  }

  func testDamagedTable() {
    var tables = Self.standard()
    tables[1].rows[10].value = ~tables[1].rows[10].mask  // outside its mask
    XCTAssertThrowsError(
      try ProResInitFirmware.extract(from: Self.image(tables, Self.standardSelectors))
    ) {
      XCTAssertEqual(
        $0 as? ProResInitFirmware.Failure, .candidates(block: "ProRes core", found: 0))
    }
  }

  func testWrongCount() {
    var tables = Self.standard()
    tables[2].rows.removeLast()
    XCTAssertThrowsError(
      try ProResInitFirmware.extract(from: Self.image(tables, Self.standardSelectors))
    ) {
      XCTAssertEqual(
        $0 as? ProResInitFirmware.Failure, .candidates(block: "SCODEC wrapper", found: 0))
    }
  }

  func testDuplicateOffset() {
    var tables = Self.standard()
    tables[0].rows[5].offset = tables[0].rows[4].offset
    XCTAssertThrowsError(
      try ProResInitFirmware.extract(from: Self.image(tables, Self.standardSelectors)))
  }

  func testTwoT6041Tables() {
    var tables = Self.standard()
    tables.append(Table(family: "prores", number: 6, rows: Self.rows(80, seed: 77)))
    let selectors = Self.standardSelectors + [Selector(family: "prores", number: 6, table: 3)]
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: Self.image(tables, selectors))) {
      XCTAssertEqual(
        $0 as? ProResInitFirmware.Failure, .candidates(block: "ProRes core", found: 2))
    }
  }

  func testMissingFamily() {
    let selectors = Array(Self.standardSelectors.prefix(2))
    XCTAssertThrowsError(
      try ProResInitFirmware.extract(from: Self.image(Self.standard(), selectors)))
  }

  func testTruncatedInput() {
    let image = Self.image(Self.standard(), Self.standardSelectors)
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: image.prefix(0x1800)))
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: Data([1, 2, 3])))
  }

  /// The __text section header of `image`: its address, then its size.
  static let textSectionAddress = 32 + 72 + 32

  private static func replacing(_ image: Data, at offset: Int, with value: UInt64) -> Data {
    var changed = image
    var bytes = Data()
    put64(&bytes, value)
    changed.replaceSubrange(offset..<(offset + 8), with: bytes)
    return changed
  }

  func testFunctionEndingPastTheAddressSpaceIsNotASelector() throws {
    // The only selector's function ends where its section does, and that end
    // wraps: it is far longer than any selector, as asahi_firmware/prores.py
    // (test_section_past_the_address_space) finds too.
    let selector = Selector(family: "prores", number: 5, table: 1)
    let image = Self.replacing(
      Self.image(Self.standard(), [selector]), at: Self.textSectionAddress + 8,
      with: UInt64.max - 0x1000)
    XCTAssertNil(try ProResInitFirmware.extract(from: image))
  }

  func testCodeFurtherIntoASectionThanAnyFileOffsetIsNotRead() throws {
    // A section from address 0 that spans the whole address space places the
    // selectors more than Int.max bytes in, outside any input.
    var image = Self.image(Self.standard(), Self.standardSelectors)
    image = Self.replacing(image, at: Self.textSectionAddress, with: 0)
    image = Self.replacing(image, at: Self.textSectionAddress + 8, with: UInt64.max)
    XCTAssertNil(try ProResInitFirmware.extract(from: image))
  }

  func testFailuresCarryNoRowData() {
    var tables = Self.standard()
    tables[0].rows[0].value = 0x1234_5678
    do {
      _ = try ProResInitFirmware.extract(from: Self.image(tables, Self.standardSelectors))
      XCTFail("damaged table accepted")
    } catch {
      XCTAssertFalse(String(describing: error).contains("12345678"))
    }
  }

  func testT8152ThinAndCollection() throws {
    let sc8152 = Self.rows(82, seed: 5)
    let sc8142 = Self.rows(82, seed: 41)
    let pr8152 = Self.rows(80, seed: 13)
    let pr8142 = Self.rows(80, seed: 53)
    let ced8152 = Self.rows(11, seed: 21)
    let ced8142 = Self.rows(11, seed: 61)
    let cedVal = Self.rows(11, seed: 71)
    let ssw8152: [(offset: UInt32, mask: UInt32, value: UInt32)] = [(0x0, 0xFF, 0x42)]
    let sswOther: [(offset: UInt32, mask: UInt32, value: UInt32)] = [(0x4, 0xFF, 0x24)]
    let tables = [
      Table(family: "scodec_sys", number: 32, rows: sc8152),
      Table(family: "scodec_sys", number: 31, rows: sc8142),
      Table(family: "prores", number: 54, rows: pr8152, underscore: false),
      Table(family: "prores", number: 53, rows: pr8142),
      Table(family: "ced", number: 273, rows: ced8152),
      Table(family: "ced", number: 271, rows: ced8142),
      Table(family: "ced", number: 272, rows: cedVal),
      Table(family: "ssw", number: 1, rows: ssw8152),
      Table(family: "ssw", number: 2, rows: sswOther),
    ]
    let selectors = [
      Selector(
        family: "scodec_sys", number: 37, soc: 0x8152, table: 0, otherSoc: 0x8142, otherTable: 1),
      Selector(
        family: "prores", number: 59, soc: 0x8152, table: 2, otherSoc: 0x8142, otherTable: 3),
      Selector(family: "ced", number: 283, soc: 0x8152, table: 4, otherSoc: 0x8142, otherTable: 5),
      Selector(family: "ced", number: 282, soc: 0x8152, table: 6, otherSoc: 0x8142, otherTable: 5),
      Selector(family: "ssw", number: 5, soc: 0x8152, table: 7, otherSoc: 0x8142, otherTable: 7),
      Selector(family: "ssw", number: 18, soc: 0x8152, table: 8),
    ]
    let callers = [
      (name: "_tunableh_die_0_soc_subsystem2_scodec_scodec_ced_default_apply_to", selector: 2),
      (
        name: "_tunableh_die_0_soc_subsystem2_scodec_scodec_ced_cllt_validation_apply_to",
        selector: 3
      ),
      (name: "_tunableh_die_0_soc_subsystem2_scodec_scodec_sys_ssw_default_apply_to", selector: 4),
      (name: "_tunableh_die_0_soc_subsystem1_display_ext0_ssw_default_apply_to", selector: 5),
    ]
    let raw = Self.image(tables, selectors, callers: callers)
    let blob = try ProResInitFirmware.extract(from: raw, chipID: 0x8152)
    let ctrl =
      ced8152 + ssw8152.map { (offset: $0.offset + 0x1000, mask: $0.mask, value: $0.value) }
    var expected = Data("APRI".utf8)
    for value: UInt32 in [1, 0x8152, 4] { Self.put32(&expected, value) }
    let blocks: [(UInt32, [(offset: UInt32, mask: UInt32, value: UInt32)])] = [
      (1, sc8152), (2, pr8152), (3, []), (4, ctrl),
    ]
    for (bid, blk) in blocks {
      Self.put32(&expected, bid)
      Self.put32(&expected, UInt32(blk.count))
      for row in blk {
        Self.put32(&expected, row.offset)
        Self.put32(&expected, row.mask)
        Self.put32(&expected, row.value)
      }
    }
    XCTAssertEqual(blob, expected)
    XCTAssertEqual(blob?.count, 2136)
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: Self.collection(raw), chipID: 0x8152), expected)
    XCTAssertNil(try ProResInitFirmware.extract(from: raw, chipID: 0x6041))
  }

  typealias Row = (offset: UInt32, mask: UInt32, value: UInt32)

  static func apri(_ soc: UInt32, _ blocks: [[Row]]) -> Data {
    var out = Data("APRI".utf8)
    for value: UInt32 in [1, soc, UInt32(blocks.count)] { put32(&out, value) }
    for (index, block) in blocks.enumerated() {
      put32(&out, UInt32(index + 1))
      put32(&out, UInt32(block.count))
      for row in block {
        put32(&out, row.offset)
        put32(&out, row.mask)
        put32(&out, row.value)
      }
    }
    return out
  }

  /// Two engines take core rows for 0x6050: the SCODEC ProRes engine (table 1)
  /// and a second engine (table 2). Only the first is the driver's.
  static func t6050Image(codecWrapper: Bool = true) -> ([Table], Data) {
    let ssw: [Row] = [(0x0, 0xFF, 0x11)]
    let tables = [
      Table(family: "scodec_sys", number: 40, rows: rows(82, seed: 7)),
      Table(family: "prores", number: 53, rows: rows(80, seed: 17)),
      Table(family: "prores", number: 88, rows: rows(80, seed: 29)),
      Table(family: "af_scodecaxi2af", number: 41, rows: rows(62, seed: 37)),
      Table(family: "ced", number: 271, rows: rows(11, seed: 43)),
      Table(family: "ssw", number: 1, rows: ssw),
    ]
    let selectors = [
      Selector(family: "scodec_sys", number: 50, soc: 0x6050, table: 0),
      Selector(family: "prores", number: 79, soc: 0x6050, table: 1),
      Selector(family: "prores", number: 93, soc: 0x6050, table: 2),
      Selector(family: "af_scodecaxi2af", number: 51, soc: 0x6050, table: 3),
      Selector(family: "ced", number: 283, soc: 0x6050, table: 4),
      Selector(family: "ssw", number: 5, soc: 0x6050, table: 5),
    ]
    var callers = [
      (
        name: "_tunableh_die_0_soc_subsystem3_s_codec_prores0_default_apply_to",
        selector: 1
      ),
      (
        name: "_tunableh_die_0_soc_subsystem4_other_prores_default_apply_to",
        selector: 2
      ),
      (name: "_tunableh_die_0_soc_subsystem3_scodec_scodec_ced_default_apply_to", selector: 4),
      (name: "_tunableh_die_0_soc_subsystem3_scodec_scodec_sys_ssw_default_apply_to", selector: 5),
    ]
    if !codecWrapper { callers.removeAll { $0.name.contains("prores0") } }
    return (tables, image(tables, selectors, callers: callers))
  }

  func testT6050CoreFromTheCodecEngine() throws {
    let (tables, raw) = Self.t6050Image()
    let ctrl =
      tables[4].rows
      + tables[5].rows.map { (offset: $0.offset + 0x1000, mask: $0.mask, value: $0.value) }
    let expected = Self.apri(0x6050, [tables[0].rows, tables[1].rows, tables[3].rows, ctrl])
    XCTAssertEqual(try ProResInitFirmware.extract(from: raw, chipID: 0x6050), expected)
    XCTAssertEqual(expected.count, 2880)
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: Self.collection(raw), chipID: 0x6050), expected)
    XCTAssertNil(try ProResInitFirmware.extract(from: raw, chipID: 0x6041))
  }

  func testT6050CoreNeedsTheCodecEngineWrapper() {
    let (_, raw) = Self.t6050Image(codecWrapper: false)
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: raw, chipID: 0x6050))
  }

  func testT8142ThinAndCollection() throws {
    // T8142 shares a CED selector with T8152 and has its own 38-row wrapper.
    let ssw: [Row] = [(0x0, 0xFF, 0x42)]
    let tables = [
      Table(family: "scodec_sys", number: 31, rows: Self.rows(82, seed: 41)),
      Table(family: "prores", number: 53, rows: Self.rows(80, seed: 53)),
      Table(family: "af_scodecaxi2af", number: 12, rows: Self.rows(38, seed: 59)),
      Table(family: "ced", number: 271, rows: Self.rows(11, seed: 61)),
      Table(family: "ced", number: 273, rows: Self.rows(11, seed: 21)),
      Table(family: "ssw", number: 1, rows: ssw),
    ]
    let selectors = [
      Selector(family: "scodec_sys", number: 37, soc: 0x8142, table: 0),
      Selector(family: "prores", number: 59, soc: 0x8142, table: 1),
      Selector(family: "af_scodecaxi2af", number: 14, soc: 0x8142, table: 2),
      Selector(family: "ced", number: 283, soc: 0x8152, table: 4, otherSoc: 0x8142, otherTable: 3),
      Selector(family: "ssw", number: 5, soc: 0x8152, table: 5, otherSoc: 0x8142, otherTable: 5),
    ]
    let callers = [
      (name: "_tunableh_die_0_soc_subsystem2_scodec_scodec_ced_default_apply_to", selector: 3),
      (name: "_tunableh_die_0_soc_subsystem2_scodec_scodec_sys_ssw_default_apply_to", selector: 4),
    ]
    let raw = Self.image(tables, selectors, callers: callers)
    let ctrl = tables[3].rows + [(offset: UInt32(0x1000), mask: UInt32(0xFF), value: UInt32(0x42))]
    let expected = Self.apri(0x8142, [tables[0].rows, tables[1].rows, tables[2].rows, ctrl])
    XCTAssertEqual(try ProResInitFirmware.extract(from: raw, chipID: 0x8142), expected)
    XCTAssertEqual(expected.count, 2592)
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: Self.collection(raw), chipID: 0x8142), expected)
    XCTAssertNil(try ProResInitFirmware.extract(from: raw, chipID: 0x6050))
  }

  static let t6031Suffixes = [
    "_s_codec_scodec_sys_default_apply_to",
    "_s_codec_prores0_default_apply_to",
    "_s_codec_af_scodecaxi2af_top_af_scodecaxi2af_default_apply_to",
  ]

  /// Per family a table for T6031/T6032 and one for a lower chip, chosen by
  /// die wrappers only (the selectors are for another chip). The die 0
  /// wrapper sends both chips to the first table; die 1 (T6032 only) can be
  /// given other routes.
  static func t6031Image(
    dieOneHigh: ((Int, Int) -> [Route])? = nil,
    inits: [(chip: UInt32?, field: UInt32)] = [(0x6031, 0), (0x6032, 0)],
    extra: [(name: String, build: (UInt64) -> Data)] = []
  ) -> ([Table], Data) {
    let tables = [
      Table(family: "scodec_sys", number: 2, rows: rows(52, seed: 3)),
      Table(family: "scodec_sys", number: 7, rows: rows(52, seed: 31)),
      Table(family: "prores", number: 1, rows: rows(65, seed: 5)),
      Table(family: "prores", number: 4, rows: rows(65, seed: 37), underscore: false),
      Table(family: "af_scodecaxi2af", number: 2, rows: rows(57, seed: 11)),
      Table(family: "af_scodecaxi2af", number: 12, rows: rows(57, seed: 41)),
    ]
    // Selectors for another chip, as every AppleProResHW image has them; they
    // reach both tables of each family and must play no part.
    let selectors = [
      Selector(
        family: "scodec_sys", number: 9, soc: 0x8132, table: 0, otherSoc: 0x8112, otherTable: 1),
      Selector(family: "prores", number: 9, soc: 0x8132, table: 2, otherSoc: 0x8112, otherTable: 3),
      Selector(
        family: "af_scodecaxi2af", number: 9, soc: 0x8132, table: 4, otherSoc: 0x8112,
        otherTable: 5),
    ]
    var wrappers = [(name: String, build: (UInt64, [UInt64]) -> Data)]()
    for (family, suffix) in t6031Suffixes.enumerated() {
      let mine = family * 2
      let other = family * 2 + 1
      let high: [Route] = [(0x6031, mine), (0x6032, mine)]
      let low: [Route] = [(0x6000, other), (0x6011, other), (0x6020, other)]
      let dieOne = dieOneHigh?(mine, other) ?? Array(high.dropFirst())
      wrappers.append(
        (
          "_tunableh_die_0_afnc_subsystem1" + suffix,
          { treeWrapper(pc: $0, addresses: $1, pivot: 0x6020, low: low, high: high) }
        ))
      wrappers.append(
        (
          "_tunableh_die_1_afnc_subsystem1" + suffix,
          { treeWrapper(pc: $0, addresses: $1, pivot: 0x6020, low: low, high: dieOne) }
        ))
      // Another engine's wrapper: same family, other suffix, other table.
      wrappers.append(
        (
          "_tunableh_die_0_afnc_subsystem0_sprotop_\(tables[mine].family)_default_apply_to",
          { treeWrapper(pc: $0, addresses: $1, pivot: 0x6020, low: [], high: [(0x6031, other)]) }
        ))
    }
    return (tables, image(tables, selectors, wrappers: wrappers, inits: inits, extra: extra))
  }

  /// (code, address) of every function whose name starts with `prefix`, the
  /// image's table addresses by name, and the image.
  static func functions(_ raw: Data, prefix: String) throws -> (
    [(code: ArraySlice<UInt8>, address: UInt64)], [String: UInt64], ProResInitFirmware.Image
  ) {
    let image = try XCTUnwrap(try ProResInitFirmware.appleProResHW([UInt8](raw)))
    var found = [(code: ArraySlice<UInt8>, address: UInt64)]()
    var tables = [String: UInt64]()
    for symbol in image.symbols {
      if symbol.name.hasSuffix(".figs") { tables[symbol.name] = symbol.value }
      guard symbol.name.hasPrefix(prefix) else { continue }
      let length = try XCTUnwrap(image.length(of: symbol))
      let start = try XCTUnwrap(image.fileOffset(symbol.value, Int(length)))
      found.append((image.bytes[start..<(start + Int(length))], symbol.value))
    }
    return (found, tables, image)
  }

  func testT6031SignedCompareTree() throws {
    let (tables, raw) = Self.t6031Image(inits: [(0x6031, 0), (0x6032, 0), (0x6000, 0)])
    // Both sides of the signed pivot resolve exactly, including the immediate
    // compare the eq/ne walk cannot follow.
    let (found, addresses, image) = try Self.functions(
      raw, prefix: "_tunableh_die_0_afnc_subsystem1_s_codec_scodec_sys")
    let wrapper = try XCTUnwrap(found.first)
    XCTAssertEqual(
      try ProResInitFirmware.evaluate(
        wrapper.code, at: wrapper.address, chipID: 0x6031,
        context: ProResInitFirmware.context(image, chipID: 0x6031)),
      addresses["_tunableh_scodec_sys_figs_2.figs"])
    XCTAssertEqual(
      try ProResInitFirmware.evaluate(
        wrapper.code, at: wrapper.address, chipID: 0x6000,
        context: ProResInitFirmware.context(image, chipID: 0x6000)),
      addresses["_tunableh_scodec_sys_figs_7.figs"])
    let expected = Self.apri(0x6031, [tables[0].rows, tables[2].rows, tables[4].rows])
    XCTAssertEqual(try ProResInitFirmware.extract(from: raw, chipID: 0x6031), expected)
    XCTAssertEqual(expected.count, 2128)
    XCTAssertEqual(try ProResInitFirmware.extract(from: raw, chipID: 0x6032), expected)
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: Self.collection(raw), chipID: 0x6031), expected)
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: Self.collection(raw), chipID: 0x6032), expected)
    XCTAssertEqual(ProResInitFirmware.name(forChipID: 0x6032), "apple/prores-t6031-init.bin")
    XCTAssertNil(try ProResInitFirmware.extract(from: raw, chipID: 0x6041))
  }

  func testT6041StandaloneEngine() throws {
    // T6041 apr1: an empty system block, the core rows and its own
    // af_proresaxi2af wrapper, from the family selectors for T6041.
    var tables =
      Self.standard() + [
        Table(family: "af_proresaxi2af", number: 52, rows: Self.rows(47, seed: 23)),
        Table(family: "af_proresaxi2af", number: 20, rows: Self.rows(47, seed: 61)),
      ]
    let selectors =
      Self.standardSelectors + [
        Selector(family: "af_proresaxi2af", number: 58, table: 3, otherSoc: 0x8140, otherTable: 4)
      ]
    let raw = Self.image(tables, selectors)
    let expected = Self.apri(0x6041, [[], tables[1].rows, tables[3].rows])
    XCTAssertEqual(expected.count, 1564)
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: raw, chipID: 0x6041, standalone: true), expected)
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: Self.collection(raw), chipID: 0x6041, standalone: true),
      expected)
    // The SCODEC engine's container is unchanged; T6040 has no such engine.
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: raw, chipID: 0x6041),
      Self.expected(Array(tables.prefix(3))))
    XCTAssertNil(try ProResInitFirmware.extract(from: raw, chipID: 0x6040, standalone: true))
    // Without the wrapper selector the block is missing.
    XCTAssertThrowsError(
      try ProResInitFirmware.extract(
        from: Self.image(tables, Self.standardSelectors), chipID: 0x6041, standalone: true))
    // A wrapper table of another length is not taken.
    tables[3].rows.removeLast()
    XCTAssertThrowsError(
      try ProResInitFirmware.extract(
        from: Self.image(tables, selectors), chipID: 0x6041, standalone: true)
    ) { error in
      XCTAssertEqual(
        error as? ProResInitFirmware.Failure, .candidates(block: "ProRes wrapper", found: 0))
    }
  }

  func testT6050StandaloneEngine() throws {
    // T6050 apr1 has core rows of its own, and its wrapper has a second table
    // that only turns on parity checks. The engine's default wrappers pick
    // the two tables; each die has its own selectors.
    let tables = [
      Table(family: "prores", number: 53, rows: Self.rows(80, seed: 17)),
      Table(family: "prores", number: 88, rows: Self.rows(80, seed: 29)),
      Table(family: "af_proresaxi2af", number: 77, rows: Self.rows(47, seed: 23)),
      Table(family: "af_proresaxi2af", number: 78, rows: Self.rows(2, seed: 61)),
    ]
    func selectors(secondaryCore: Int) -> [Selector] {
      [
        Selector(family: "prores", number: 79, soc: 0x6050, table: 0),
        Selector(family: "prores", number: 93, soc: 0x6050, table: 1),
        Selector(family: "prores", number: 104, soc: 0x6050, table: secondaryCore),
        Selector(family: "af_proresaxi2af", number: 87, soc: 0x6050, table: 2),
        Selector(family: "af_proresaxi2af", number: 95, soc: 0x6050, table: 2),
        Selector(family: "af_proresaxi2af", number: 88, soc: 0x6050, table: 3),
      ]
    }
    let primary = "_tunableh_primary_gfx_die_soc_subsystem1_sprotop_prores"
    let secondary = "_tunableh_secondary_gfx_die_soc_subsystem1_sprotop_prores"
    let codec = (
      name: "_tunableh_primary_cpu_die_soc_subsystem7_s_codec_prores0_default_apply_to",
      selector: 0
    )
    let core = [
      (name: primary + "_default_apply_to", selector: 1),
      (name: secondary + "_default_apply_to", selector: 2),
    ]
    let wrapper = [
      (name: primary + "_axi2af_af_proresaxi2af_default_apply_to", selector: 3),
      (name: secondary + "_axi2af_af_proresaxi2af_default_apply_to", selector: 4),
      (name: primary + "_axi2af_af_proresaxi2af_parity_check_enable_apply_to", selector: 5),
    ]
    let raw = Self.image(tables, selectors(secondaryCore: 1), callers: [codec] + core + wrapper)
    let expected = Self.apri(0x6050, [[], tables[1].rows, tables[2].rows])
    XCTAssertEqual(expected.count, 1564)
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: raw, chipID: 0x6050, standalone: true), expected)
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: Self.collection(raw), chipID: 0x6050, standalone: true),
      expected)
    XCTAssertNil(try ProResInitFirmware.extract(from: raw, chipID: 0x6041, standalone: true))
    // The SCODEC engine's core rows are never taken for this engine.
    XCTAssertThrowsError(
      try ProResInitFirmware.extract(
        from: Self.image(tables, selectors(secondaryCore: 1), callers: [codec] + wrapper),
        chipID: 0x6050, standalone: true))
    // Dies that pick different core tables are refused.
    XCTAssertThrowsError(
      try ProResInitFirmware.extract(
        from: Self.image(tables, selectors(secondaryCore: 0), callers: [codec] + core + wrapper),
        chipID: 0x6050, standalone: true)
    ) { error in
      XCTAssertEqual(
        error as? ProResInitFirmware.Failure, .candidates(block: "ProRes core", found: 2))
    }
  }

  func testT6031StandaloneEngine() throws {
    // T6031/T6032 apr1: the standalone engine's own die wrappers choose the
    // core and wrapper tables; the SCODEC engine's wrappers and the selectors
    // for another chip play no part.
    let tables = [
      Table(family: "prores", number: 1, rows: Self.rows(65, seed: 5)),
      Table(family: "prores", number: 4, rows: Self.rows(65, seed: 37), underscore: false),
      Table(family: "af_proresaxi2af", number: 1, rows: Self.rows(35, seed: 11)),
      Table(family: "af_proresaxi2af", number: 10, rows: Self.rows(35, seed: 41)),
    ]
    let selectors = [
      Selector(family: "prores", number: 9, soc: 0x8132, table: 1, otherSoc: 0x8112, otherTable: 0),
      Selector(
        family: "af_proresaxi2af", number: 9, soc: 0x8132, table: 3, otherSoc: 0x8112,
        otherTable: 2),
    ]
    var wrappers = [(name: String, build: (UInt64, [UInt64]) -> Data)]()
    for (mine, other, suffix) in [
      (0, 1, "_sprotop_prores_default_apply_to"),
      (2, 3, "_sprotop_prores_axi2af_af_proresaxi2af_default_apply_to"),
    ] {
      let high: [Route] = [(0x6031, mine), (0x6032, mine)]
      let low: [Route] = [(0x6000, other), (0x6020, other)]
      wrappers.append(
        (
          "_tunableh_die_0_afnc_subsystem0" + suffix,
          { Self.treeWrapper(pc: $0, addresses: $1, pivot: 0x6020, low: low, high: high) }
        ))
      wrappers.append(
        (
          "_tunableh_die_1_afnc_subsystem0" + suffix,
          {
            Self.treeWrapper(
              pc: $0, addresses: $1, pivot: 0x6020, low: low, high: Array(high.dropFirst()))
          }
        ))
    }
    // The SCODEC engine's core wrapper sends T6031 to the other table.
    wrappers.append(
      (
        "_tunableh_die_0_afnc_subsystem1_s_codec_prores0_default_apply_to",
        { Self.treeWrapper(pc: $0, addresses: $1, pivot: 0x6020, low: [], high: [(0x6031, 1)]) }
      ))
    let raw = Self.image(
      tables, selectors, wrappers: wrappers, inits: [(0x6031, 0), (0x6032, 0)])
    let expected = Self.apri(0x6031, [[], tables[0].rows, tables[2].rows])
    XCTAssertEqual(expected.count, 1240)
    for chip: UInt64 in [0x6031, 0x6032] {
      XCTAssertEqual(
        try ProResInitFirmware.extract(from: raw, chipID: chip, standalone: true), expected)
    }
    XCTAssertEqual(
      try ProResInitFirmware.extract(from: Self.collection(raw), chipID: 0x6032, standalone: true),
      expected)
    XCTAssertNil(try ProResInitFirmware.extract(from: raw, chipID: 0x6041, standalone: true))
    XCTAssertNil(try ProResInitFirmware.extract(from: raw, chipID: 0x6030, standalone: true))
  }

  func testT6031ChipFallingThroughToRet() throws {
    // T6032 in the tree but routed to the return: no table, no file.
    let (_, raw) = Self.t6031Image(dieOneHigh: { _, _ in [(0x6032, nil)] })
    let (found, _, image) = try Self.functions(raw, prefix: "_tunableh_die_1_")
    XCTAssertEqual(found.count, 3)
    for wrapper in found {
      for chip: UInt64 in [0x6032, 0x6033] {
        XCTAssertNil(
          try ProResInitFirmware.evaluate(
            wrapper.code, at: wrapper.address, chipID: chip,
            context: ProResInitFirmware.context(image, chipID: chip)))
      }
    }
    // Die 0 still applies to T6032 and picks its table.
    XCTAssertNotNil(try ProResInitFirmware.extract(from: raw, chipID: 0x6032))

    let tables = [
      Table(family: "scodec_sys", number: 2, rows: Self.rows(52, seed: 3)),
      Table(family: "prores", number: 1, rows: Self.rows(65, seed: 5)),
    ]
    let wrappers = Self.t6031Suffixes.map { suffix in
      (
        name: "_tunableh_die_0_afnc_subsystem1" + suffix,
        build: { (pc: UInt64, addresses: [UInt64]) -> Data in
          Self.treeWrapper(
            pc: pc, addresses: addresses, pivot: 0x6020, low: [], high: [(0x6032, nil)])
        }
      )
    }
    let selector = Selector(family: "prores", number: 9, soc: 0x8132, table: 1)
    let none = Self.image(tables, [selector], wrappers: wrappers)
    XCTAssertNil(try ProResInitFirmware.extract(from: none, chipID: 0x6032))
    XCTAssertNil(try ProResInitFirmware.extract(from: none, chipID: 0x6031))
  }

  func testT6031DieWrappersDisagree() throws {
    let (_, raw) = Self.t6031Image(dieOneHigh: { _, other in [Route(chip: 0x6032, table: other)] })
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: raw, chipID: 0x6032)) {
      XCTAssertEqual($0 as? ProResInitFirmware.Failure, .disagreement(block: "SCODEC-system"))
    }
    // T6031 has no die 1 route, so only die 0 applies.
    XCTAssertNotNil(try ProResInitFirmware.extract(from: raw, chipID: 0x6031))
  }

  func testT6031MissingFamilyWrapper() {
    let tables = Array(Self.t6031Image().0.prefix(4))
    let wrappers = [
      (
        name: "_tunableh_die_0_afnc_subsystem1" + Self.t6031Suffixes[0],
        build: { (pc: UInt64, addresses: [UInt64]) -> Data in
          Self.treeWrapper(
            pc: pc, addresses: addresses, pivot: 0x6020, low: [], high: [(0x6031, 0)])
        }
      )
    ]
    let selector = Selector(family: "prores", number: 9, soc: 0x8132, table: 2)
    let raw = Self.image(tables, [selector], wrappers: wrappers, inits: [(0x6031, 0)])
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: raw, chipID: 0x6031)) {
      XCTAssertEqual(
        $0 as? ProResInitFirmware.Failure, .malformed("2 ProRes block(s) without a selector"))
    }
  }

  func testT6031ContextFieldNeedsProof() throws {
    // The wrappers branch on the context's field at offset 8. Without
    // _tunableh_init calls for the chip, or with calls that disagree, its
    // value is unknown: unresolved, never taken as 0.
    let unproven: [[(chip: UInt32?, field: UInt32)]] = [
      [], [(0x6040, 0)], [(0x6031, 0), (0x6031, 1)],
    ]
    for inits in unproven {
      let (_, raw) = Self.t6031Image(inits: inits)
      XCTAssertThrowsError(try ProResInitFirmware.extract(from: raw, chipID: 0x6031)) {
        XCTAssertEqual($0 as? ProResInitFirmware.Failure, .malformed("unresolved die wrapper"))
      }
    }
    // Proven non-zero: every wrapper returns without a table.
    let (_, nonZero) = Self.t6031Image(inits: [(0x6031, 1), (0x6032, 1)])
    XCTAssertNil(try ProResInitFirmware.extract(from: nonZero, chipID: 0x6031))
    // An init that does more than store its arguments proves nothing.
    let (_, raw) = Self.t6031Image()
    let image = try XCTUnwrap(try ProResInitFirmware.appleProResHW([UInt8](raw)))
    XCTAssertEqual(ProResInitFirmware.context(image, chipID: 0x6031).fields[8], 0)
    let start = try XCTUnwrap(image.fileOffset(Self.initAddress, 4))
    var patched = raw
    // STR x9, [x8, #8]
    patched.replaceSubrange((start + 16)..<(start + 20), with: [0x09, 0x05, 0x00, 0xF9])
    let patchedImage = try XCTUnwrap(try ProResInitFirmware.appleProResHW([UInt8](patched)))
    XCTAssertNil(ProResInitFirmware.context(patchedImage, chipID: 0x6031).fields[8])
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: patched, chipID: 0x6031)) {
      XCTAssertEqual($0 as? ProResInitFirmware.Failure, .malformed("unresolved die wrapper"))
    }
  }

  static func words(_ values: [UInt32]) -> Data {
    var data = Data()
    for value in values { put32(&data, value) }
    return data
  }

  static func call(_ pc: UInt64, to target: UInt64, link: Bool = true) -> UInt32 {
    let delta = Int64(bitPattern: target &- pc) >> 2
    return (link ? 0x9400_0000 : 0x1400_0000) | (UInt32(truncatingIfNeeded: delta) & 0x3FF_FFFF)
  }

  func testT6031ContextCallsThatMayBeThisChip() throws {
    // A call whose x0 comes from a register may be this chip's: it must agree.
    let (_, disagreeing) = Self.t6031Image(inits: [(0x6031, 0), (0x6032, 0), (nil, 1)])
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: disagreeing, chipID: 0x6031)) {
      XCTAssertEqual($0 as? ProResInitFirmware.Failure, .malformed("unresolved die wrapper"))
    }
    let (_, agreeing) = Self.t6031Image(inits: [(0x6031, 0), (0x6032, 0), (nil, 0)])
    XCTAssertNotNil(try ProResInitFirmware.extract(from: agreeing, chipID: 0x6031))
  }

  func testT6031ContextArgumentOverwrittenByALoad() throws {
    // LDP x3, x1 after MOVZ x1: x1 at the call is not the constant.
    let build = { (pc: UInt64) -> Data in
      Self.words([
        0x5280_0000 | 0x6031 << 5,  // MOVZ w0, #0x6031
        0xD280_0001,  // MOVZ x1, #0
        0xA940_0663,  // LDP x3, x1, [x19]
        Self.call(pc + 12, to: Self.initAddress), 0xD65F_03C0,
      ])
    }
    let (_, raw) = Self.t6031Image(extra: [("_set_tunables_ldp", build)])
    let image = try XCTUnwrap(try ProResInitFirmware.appleProResHW([UInt8](raw)))
    XCTAssertNil(ProResInitFirmware.context(image, chipID: 0x6031).fields[8])
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: raw, chipID: 0x6031))
  }

  func testT6031ContextInitReachedOtherThanByACall() throws {
    // A tail branch to init, or its address taken, hides calls: no proof.
    let tail = { (pc: UInt64) -> Data in
      Self.words([Self.call(pc, to: Self.initAddress, link: false)])
    }
    let address = { (pc: UInt64) -> Data in
      Self.words([
        Self.adrp(16, pc: pc, target: Self.initAddress),
        0x9100_0210 | UInt32(Self.initAddress & 0xFFF) << 10,  // ADD x16, x16, #lo12
        0xD65F_03C0,
      ])
    }
    for (name, build) in [("_tail", tail), ("_address", address)] {
      let (_, raw) = Self.t6031Image(extra: [(name, build)])
      let image = try XCTUnwrap(try ProResInitFirmware.appleProResHW([UInt8](raw)))
      XCTAssertNil(ProResInitFirmware.context(image, chipID: 0x6031).fields[8], name)
      XCTAssertThrowsError(try ProResInitFirmware.extract(from: raw, chipID: 0x6031))
    }
  }

  func testT6031ContextInitWithANarrowStore() throws {
    // STRB w9, [x8, #8] in init: the field may not be the argument.
    let (_, raw) = Self.t6031Image()
    let image = try XCTUnwrap(try ProResInitFirmware.appleProResHW([UInt8](raw)))
    let start = try XCTUnwrap(image.fileOffset(Self.initAddress, 4))
    var patched = raw
    patched.replaceSubrange((start + 16)..<(start + 20), with: [0x09, 0x21, 0x00, 0x39])
    let patchedImage = try XCTUnwrap(try ProResInitFirmware.appleProResHW([UInt8](patched)))
    XCTAssertNil(ProResInitFirmware.context(patchedImage, chipID: 0x6031).fields[8])
  }

  func testT6031ContextOnlyFromDeviceGetter() {
    // x0 after a call to anything but a device getter is not the context.
    let tables = [Table(family: "prores", number: 1, rows: Self.rows(65, seed: 5))]
    let wrappers = [
      (
        name: "_tunableh_die_0_x" + Self.t6031Suffixes[1],
        build: { (pc: UInt64, addresses: [UInt64]) -> Data in
          var code = Self.treeWrapper(
            pc: pc, addresses: addresses, pivot: 0x6020, low: [], high: [(0x6031, 0)])
          let delta = Int64(bitPattern: Self.initAddress &- pc) >> 2
          let call = 0x9400_0000 | (UInt32(truncatingIfNeeded: delta) & 0x3FF_FFFF)
          code.replaceSubrange(0..<4, with: withUnsafeBytes(of: call.littleEndian) { Data($0) })
          return code
        }
      )
    ]
    let selector = Selector(family: "prores", number: 9, soc: 0x8132, table: 0)
    let raw = Self.image(tables, [selector], wrappers: wrappers, inits: [(0x6031, 0)])
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: raw, chipID: 0x6031)) {
      XCTAssertEqual($0 as? ProResInitFirmware.Failure, .malformed("unresolved die wrapper"))
    }
  }

  func testT6031UnresolvedWrapper() {
    // A compare on a register the wrapper never loaded cannot be resolved.
    let tables = [Table(family: "prores", number: 1, rows: Self.rows(65, seed: 5))]
    let wrappers = [
      (
        name: "_tunableh_die_0_x" + Self.t6031Suffixes[1],
        build: { (pc: UInt64, addresses: [UInt64]) -> Data in
          var code = Self.treeWrapper(
            pc: pc, addresses: addresses, pivot: 0x6020, low: [], high: [(0x6031, 0)])
          code.replaceSubrange(12..<16, with: [0x1F, 0x01, 0x0A, 0xEB])  // CMP x8, x10
          return code
        }
      )
    ]
    let selector = Selector(family: "prores", number: 9, soc: 0x8132, table: 0)
    let raw = Self.image(tables, [selector], wrappers: wrappers)
    XCTAssertThrowsError(try ProResInitFirmware.extract(from: raw, chipID: 0x6031)) {
      XCTAssertEqual($0 as? ProResInitFirmware.Failure, .malformed("unresolved die wrapper"))
    }
  }

  func testEvaluateSignedConditions() {
    // (cond, first, second, taken): signed and unsigned orders differ.
    let cases: [(UInt32, UInt64, UInt64, Bool)] = [
      (0xC, 1, UInt64.max, true), (0x8, 1, UInt64.max, false),
      (0xB, UInt64.max, 1, true), (0x3, UInt64.max, 1, false),
      (0xD, 5, 5, true), (0xA, 4, 5, false), (0x0, 5, 5, true), (0x1, 5, 5, false),
      (0x2, 5, 4, true), (0x9, 5, 4, false), (0xE, 0, 1, true),
    ]
    for (cond, first, second, taken) in cases {
      XCTAssertEqual(
        ProResInitFirmware.condition(
          cond, ProResInitFirmware.Flags(first: first, second: second, width: 64)),
        taken, String(cond, radix: 16))
    }
    XCTAssertEqual(
      ProResInitFirmware.condition(
        0xC, ProResInitFirmware.Flags(first: 1, second: 0xFFFF_FFFF, width: 32)), true)
    XCTAssertNil(ProResInitFirmware.condition(0x0, nil))
  }

  func testChips() throws {
    XCTAssertTrue(ProResInitFirmware.applies(toChipID: 0x6031))
    XCTAssertTrue(ProResInitFirmware.applies(toChipID: 0x6032))
    XCTAssertTrue(ProResInitFirmware.applies(toChipID: 0x6040))
    XCTAssertTrue(ProResInitFirmware.applies(toChipID: 0x6041))
    XCTAssertTrue(ProResInitFirmware.applies(toChipID: 0x6050))
    XCTAssertTrue(ProResInitFirmware.applies(toChipID: 0x8132))
    XCTAssertTrue(ProResInitFirmware.applies(toChipID: 0x8142))
    XCTAssertTrue(ProResInitFirmware.applies(toChipID: 0x8152))
    XCTAssertEqual(ProResInitFirmware.name(forChipID: 0x6031), "apple/prores-t6031-init.bin")
    XCTAssertEqual(ProResInitFirmware.name(forChipID: 0x6032), "apple/prores-t6031-init.bin")
    XCTAssertEqual(ProResInitFirmware.name(forChipID: 0x6040), "apple/prores-t6041-init.bin")
    XCTAssertEqual(
      ProResInitFirmware.name(forChipID: 0x6031, standalone: true),
      "apple/prores-t6031-standalone-init.bin")
    XCTAssertEqual(
      ProResInitFirmware.name(forChipID: 0x6032, standalone: true),
      "apple/prores-t6031-standalone-init.bin")
    XCTAssertEqual(
      ProResInitFirmware.name(forChipID: 0x6041, standalone: true),
      "apple/prores-t6041-standalone-init.bin")
    XCTAssertEqual(
      ProResInitFirmware.name(forChipID: 0x6050, standalone: true),
      "apple/prores-t6050-standalone-init.bin")
    XCTAssertNil(ProResInitFirmware.name(forChipID: 0x6040, standalone: true))
    XCTAssertEqual(ProResInitFirmware.name(forChipID: 0x6041), "apple/prores-t6041-init.bin")
    XCTAssertEqual(ProResInitFirmware.name(forChipID: 0x6050), "apple/prores-t6050-init.bin")
    XCTAssertEqual(ProResInitFirmware.name(forChipID: 0x8132), "apple/prores-t8132-init.bin")
    XCTAssertEqual(ProResInitFirmware.name(forChipID: 0x8142), "apple/prores-t8142-init.bin")
    XCTAssertEqual(ProResInitFirmware.name(forChipID: 0x8152), "apple/prores-t8152-init.bin")
    for chip: UInt64 in [0x6000, 0x6020, 0x6030, 0x8103, 0x8140] {
      XCTAssertFalse(ProResInitFirmware.applies(toChipID: chip), String(chip, radix: 16))
    }
    // asahi_firmware/prores.py keys the Linux-side collection on the same chips.
    let python = try String(
      contentsOf: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("asahi_firmware/prores.py"),
      encoding: .utf8)
    let line = try XCTUnwrap(
      python.split(separator: "\n").first { $0.hasPrefix("CHIPS = frozenset({") })
    let listed = try line.dropFirst("CHIPS = frozenset({".count).prefix { $0 != "}" }
      .split(separator: ",").map {
        try XCTUnwrap(UInt64($0.trimmingCharacters(in: .whitespaces).dropFirst(2), radix: 16))
      }
    XCTAssertEqual(Set(listed), ProResInitFirmware.chipIDs)
  }
}
