import Foundation

/// A staged Stage 1 re-enrolls only after the same checks as setup; nothing
/// here runs bputil or kmutil.
@main struct Stage1ReenrollmentCheck {
  static let base: UInt64 = 0xFFFF_FE00_0700_4000
  static let esp = "3ce364b1-1de6-4418-a00d-5b2d95884ad7"
  static let t8140: UInt64 = 0x8140
  static let t8103: UInt64 = 0x8103

  static func le<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian, Array.init)
  }

  static func crc32(_ bytes: [UInt8]) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in bytes {
      crc ^= UInt32(byte)
      for _ in 0..<8 { crc = crc >> 1 ^ (crc & 1 == 0 ? 0 : 0xEDB8_8320) }
    }
    return ~crc
  }

  /// aura's Stage 1 configuration block, filled for `uuid` and `path`.
  static func block(uuid: String, path: String) -> [UInt8] {
    let encoded = Array((";" + path).utf8)
    var body = le(UInt32(1)) + le(UInt32(0)) + Array(uuid.utf8)
    body += [UInt8](repeating: 0, count: 4) + encoded
    body += [UInt8](repeating: 0, count: 192 - encoded.count)
    return Array("AURORA-S1-CFG01\0".utf8) + body + le(crc32(body))
  }

  static func raw(uuid: String = esp, path: String) -> Data {
    let code = [UInt8](repeating: 0x5A, count: 0x40)
    return Data(code + block(uuid: uuid, path: path) + code)
  }

  /// A fileset boot object without __TEXT_BOOT_EXEC carrying `raw`.
  static func object(carrying raw: Data) -> Data {
    let segments: [(String, UInt64, UInt64)] = [
      ("__TEXT", 0, 0x8000), ("__TEXT_EXEC", 0x8000, 0x8000), ("__PRELINK_INFO", 0x10000, 0x4000),
      ("__LINKEDIT", 0x14000, 0x4000),
    ]
    var commands: [UInt8] = []
    for (name, offset, size) in segments {
      commands += le(UInt32(0x19)) + le(UInt32(72))
      commands += Array(name.utf8) + [UInt8](repeating: 0, count: 16 - name.utf8.count)
      commands += le(base + offset) + le(size) + le(offset) + le(size)
      commands += le(UInt32(1)) + le(UInt32(1)) + le(UInt32(0)) + le(UInt32(0))
    }
    var registers = [UInt64](repeating: 0, count: 34)
    registers[32] = base + 0x8800
    commands += le(UInt32(5)) + le(UInt32(16 + 34 * 8)) + le(UInt32(6)) + le(UInt32(0x44))
    for register in registers { commands += le(register) }
    var bytes = le(UInt32(0xFEED_FACF)) + le(UInt32(0x0100_000C)) + le(UInt32(0xC000_0002))
    bytes += le(UInt32(12)) + le(UInt32(segments.count + 1)) + le(UInt32(commands.count))
    bytes += le(UInt32(0)) + le(UInt32(0)) + commands
    var data = Data(bytes + [UInt8](repeating: 0, count: 0x18000 - bytes.count))
    data.replaceSubrange(0x8000..<(0x8000 + raw.count), with: raw)
    return data
  }

  static func receipt(
    stage1: Data, stage2Path: String = "m1n1/boot.bin", mode: String = "macho",
    executeWindowSize: UInt64? = nil
  ) -> [String: Any] {
    var fields: [String: Any] = [
      "schema": 1, "status": "installed", "mode": mode, "stage2Path": stage2Path,
      "stage1SHA256": RecoveryDigest.sha256(stage1), "recoveryAccountRequired": true,
      "operation": "/kept",
    ]
    if let executeWindowSize { fields["executeWindowSize"] = executeWindowSize }
    return fields
  }

  static func manifest(staged: Data, mode: AuraBootMode = .macho, espPath: String)
    -> [String: Any]
  {
    [
      "schema": 2, "defaultMode": mode.rawValue, "modes": [mode.rawValue: ["espPath": espPath]],
      "files": [mode.stage1Path: ["sha256": RecoveryDigest.sha256(staged), "bytes": staged.count]],
    ]
  }

  static func refuses(_ expected: Stage1ReenrollmentError, _ why: String, _ body: () throws -> Void)
  {
    do {
      try body()
      preconditionFailure("accepted: \(why)")
    } catch let error as Stage1ReenrollmentError {
      precondition(error == expected, "\(why): \(error)")
      precondition(error.errorDescription?.contains("Nothing was changed") == true, why)
    } catch {
      preconditionFailure("\(why): \(error)")
    }
  }

  static func ownerChecks() throws {
    let path = AuraStage1Format.standardStage2Path
    let owner = Data(repeating: 7, count: 32)
    let other = Data(repeating: 9, count: 32)
    let operation = "operation-" + UUID().uuidString
    var template = object(carrying: raw(path: path))
    var keys = Stage1KeyBlock.magic
    keys.append(contentsOf: le(UInt32(1)))
    keys.append(Data(count: Stage1KeyBlock.fieldsSize))
    template.replaceSubrange(0x9000..<(0x9000 + keys.count), with: keys)
    template.replaceSubrange(0x8808..<0x8810, with: "AURALOAD".utf8)
    template.replaceSubrange(0x8818..<0x8820, with: le(UInt64(0x8000)))
    let earlier = try Stage1KeyBlock.filled(
      template, keys: [owner], minimumSecurityVersion: 42)
    let active = RecoveryDigest.sha256(Data("installed".utf8))
    let baseline = RecoveryDigest.sha256(Data("factory".utf8))
    let original: [String: Any] = [
      "startupKeys": "owner", "operation": "/Volumes/Aurora/State/" + operation,
      "stage2Path": path, "stage2SHA256": baseline, "secureBootEnforce": "off",
    ]
    var candidate = template
    candidate[0xA000] = 0xff
    func preserving(
      _ record: [String: Any], old: Data = earlier, expected: [Data] = [owner],
      espDigest: String = active, requested: Bool = false
    ) throws -> Data {
      try Stage1Enrollment.preservingOwner(
        candidate, previous: old, receipt: record, expectedKeys: expected,
        installedStage2: espDigest, requestedEnforcement: requested)
    }
    let updated = try preserving(original)
    let filled = try Stage1KeyBlock.read(updated)
    precondition(filled?.minimumSecurityVersion == 42 && filled?.enforce == false)
    precondition(filled?.keys == [owner] && updated[0xA000] == 0xff)
    let fields = try Stage1Enrollment.fields(
      image: updated, object: updated, mode: .standard, operation: operation,
      installedStage2: active, owner: true)
    precondition(fields["enrolledStage1SHA256"] == RecoveryDigest.sha256(updated))
    precondition(fields["enrolledObjectSHA256"] != RecoveryDigest.sha256(template))
    precondition(fields["installedStage2SHA256"] == active && active != baseline)
    precondition(fields["stage1MinimumSecurityVersion"] == "42")
    precondition(fields["stage1SignaturePolicy"] == "audit")
    let record = original.merging(fields) { _, value in value }
    let source = RecoveryDigest.sha256(template)
    var existing = receipt(stage1: template, stage2Path: path, mode: "macho-standard")
    existing["ownerStage2PublicKey"] = String(repeating: "07", count: 32)
    existing["ownerStage1TemplateSHA256"] = source
    let unchanged = try Stage1Reenrollment.verify(
      stage1: template, mode: .standard, chipID: t8103, espUUID: esp, stage2Path: path,
      receipt: existing, stage2Bytes: 10, secureTemplateSHA256: source)
    precondition(unchanged == nil)
    let newSource = try Stage1Reenrollment.verify(
      stage1: template, mode: .standard, chipID: t8103, espUUID: esp, stage2Path: path,
      receipt: existing, stage2Bytes: 10, secureTemplateSHA256: baseline)
    precondition(newSource != nil)
    var package = manifest(staged: template, mode: .standard, espPath: path)
    var files = package["files"] as! [String: [String: Any]]
    files[AuraBootMode.ownerKeyStage1Path] = ["sha256": baseline]
    package["files"] = files
    let pending = Stage1Reenrollment.pending(
      receipt: existing, hasPendingInstallation: false, bootMode: "macho-standard",
      stage2Path: path, manifest: package)
    precondition(pending == newSource)
    let roundTrip =
      try JSONSerialization.jsonObject(
        with: JSONSerialization.data(withJSONObject: record)) as! [String: Any]
    let repeated = try preserving(roundTrip, old: updated, espDigest: baseline)
    precondition(repeated == updated)
    let both = try Stage1KeyBlock.filled(template, keys: [other, owner], minimumSecurityVersion: 9)
    let bothRecord = original.merging(["startupKeys": "both"]) { _, value in value }
    let carried = try preserving(bothRecord, old: both, expected: [other, owner])
    let bothBlock = try Stage1KeyBlock.read(carried)
    precondition(bothBlock?.keys == [other, owner] && bothBlock?.minimumSecurityVersion == 9)
    refuses(.uncertainPolicy, "changed trust set") {
      _ = try preserving(original, expected: [other])
    }
    refuses(.uncertainPolicy, "enforcement from configuration") {
      _ = try preserving(original, requested: true)
    }
    for (name, value) in [
      ("enrolledStage1Operation", "../" + operation), ("stage1SignaturePolicy", "enforce"),
      ("enrolledObjectSHA256", baseline), ("installedStage2SHA256", "absent"),
      ("stage1MinimumSecurityVersion", "1"), ("stage2Path", AuraStage1Format.confinedStage2Path),
      ("secureBootEnforce", "on"),
    ] {
      var damaged = record
      damaged[name] = value
      refuses(.uncertainPolicy, "inconsistent \(name)") {
        _ = try preserving(damaged, old: updated)
      }
    }
    var partial = record
    partial.removeValue(forKey: "enrolledStage1Operation")
    refuses(.uncertainPolicy, "new receipt with missing operation") { _ = try preserving(partial) }
    // Only prior enforcement with unchanged evidence may survive a refresh.
    let strict = try Stage1KeyBlock.filled(
      template, keys: [owner], minimumSecurityVersion: UInt32.max, enforce: true)
    let unfilled = candidate
    candidate = strict
    refuses(.uncertainPolicy, "pre-filled template with conflicting policy") {
      _ = try preserving(original)
    }
    candidate = unfilled
    var strictRecord = original
    strictRecord["secureBootEnforce"] = "on"
    refuses(.uncertainPolicy, "legacy object without Stage 2 evidence") {
      _ = try preserving(strictRecord, old: strict)
    }
    let strictFields = try Stage1Enrollment.fields(
      image: strict, object: strict, mode: .standard, operation: operation,
      installedStage2: active, owner: true)
    strictRecord.merge(strictFields) { _, value in value }
    let preserved = try preserving(strictRecord, old: strict)
    let strictBlock = try Stage1KeyBlock.read(preserved)
    precondition(strictBlock?.enforce == true && strictBlock?.minimumSecurityVersion == UInt32.max)
    refuses(.uncertainPolicy, "different active Stage 2") {
      _ = try preserving(strictRecord, old: strict, espDigest: baseline)
    }
    try Stage1Enrollment.requireRestorableStage2(receipt: [:], sha256: baseline)
    try Stage1Enrollment.requireRestorableStage2(receipt: original, sha256: baseline)
    try Stage1Enrollment.requireRestorableStage2(receipt: strictRecord, sha256: active)
    refuses(.uncertainPolicy, "restoring a different Stage 2 under enforcement") {
      try Stage1Enrollment.requireRestorableStage2(receipt: strictRecord, sha256: baseline)
    }
    // A real sparse file checks that the object digest includes the hole and
    // rewritten load commands. The image digest still identifies the input.
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let espDir = root.appendingPathComponent("m1n1")
    try fm.createDirectory(at: espDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let expanded = try MachOBootObject.expandExecuteWindow(updated)
    let file = root.appendingPathComponent("stage1")
    try expanded.write(to: file)
    let padded = try Data(contentsOf: file, options: .alwaysMapped)
    let paddedFields = try Stage1Enrollment.fields(
      image: updated, object: padded, mode: .macho, operation: operation,
      installedStage2: active, owner: true)
    precondition(paddedFields["enrolledStage1SHA256"] == fields["enrolledStage1SHA256"])
    precondition(paddedFields["enrolledObjectSHA256"] == RecoveryDigest.sha256(padded))
    precondition(paddedFields["enrolledObjectSHA256"] != fields["enrolledObjectSHA256"])
    let fromPadded = try preserving(original, old: padded)
    precondition(fromPadded == updated)
    let stage1Link = root.appendingPathComponent("link")
    try fm.createSymbolicLink(at: stage1Link, withDestinationURL: root)
    refuses(.uncertainPolicy, "symbolic link to an operation") {
      _ = try Stage1Enrollment.object(in: stage1Link)
    }
    do {
      _ = try Stage1Enrollment.fields(
        image: updated, object: earlier, mode: .standard, operation: operation,
        installedStage2: active, owner: true)
      preconditionFailure("captured the wrong input to kmutil")
    } catch Stage1ReenrollmentError.changedImage {}
    let target = root.appendingPathComponent(path)
    try Data("installed".utf8).write(to: target)
    let digest = try Stage1Enrollment.stage2Digest(esp: root, mode: .standard)
    precondition(digest == active)
    for path in ["aura-try", path + ".next", path + ".next.json"] {
      let pending = root.appendingPathComponent(path)
      try Data().write(to: pending)
      refuses(.trialPending, path) {
        _ = try Stage1Enrollment.stage2Digest(esp: root, mode: .standard)
      }
      try fm.removeItem(at: pending)
    }
    try fm.removeItem(at: target)
    try fm.createSymbolicLink(at: target, withDestinationURL: file)
    refuses(.missingStage2(path: path), "symbolic link") {
      _ = try Stage1Enrollment.stage2Digest(esp: root, mode: .standard)
    }
    try fm.removeItem(at: target)
    for afterAuthorization in [false, true] {
      var authorized = false
      try Data("installed".utf8).write(to: target)
      do {
        try Stage1ReenrollmentRunner.run(
          stage: { if !afterAuthorization { try Data("changed".utf8).write(to: target) } },
          revalidate: {
            guard try Stage1Enrollment.stage2Digest(esp: root, mode: .standard) == digest else {
              throw Stage1ReenrollmentError.changedImage
            }
          },
          authorizePolicy: {
            authorized = true
            try Data("changed".utf8).write(to: target)
          },
          enroll: { fatalError() }, record: { fatalError() }, finish: { fatalError() })
        preconditionFailure("accepted an ESP change")
      } catch Stage1ReenrollmentError.changedImage {}
      precondition(authorized == afterAuthorization)
    }
  }

  static func main() throws {
    try ownerChecks()
    // An Alpha 17 installation: an unpadded object that loads m1n1/boot.bin.
    let earlier = object(carrying: raw(path: "m1n1/boot.bin"))
    let staged = object(carrying: raw(path: "m1n1/boot-ctxr.bin"))
    try MachOBootObject.check(staged)
    let confined = AuraStage1Format.confinedStage2Path

    // A recognized installation with a staged update is offered it.
    let enrolled = receipt(stage1: earlier)
    let pending = Stage1Reenrollment.pending(
      receipt: enrolled, hasPendingInstallation: false, bootMode: "macho", stage2Path: confined,
      manifest: manifest(staged: staged, espPath: confined))
    precondition(
      pending
        == Stage1Reenrollment(
          mode: .macho, stage1SHA256: RecoveryDigest.sha256(staged), stage2Path: confined))
    let update = try Stage1Reenrollment.verify(
      stage1: staged, mode: .macho, chipID: t8140, espUUID: esp.uppercased(),
      stage2Path: confined, receipt: enrolled, stage2Bytes: 1 << 20)
    precondition(update == pending)
    // An M1 to M3 Mac an earlier installer enrolled raw moves to the unpadded object.
    let rawStaged = object(carrying: raw(path: "m1n1/boot.bin"))
    let rawUpdate = try Stage1Reenrollment.verify(
      stage1: rawStaged, mode: .standard, chipID: t8103, espUUID: esp, stage2Path: "m1n1/boot.bin",
      receipt: receipt(stage1: raw(uuid: esp, path: "m1n1/boot.bin"), mode: "raw"),
      stage2Bytes: 20 << 20)
    precondition(rawUpdate?.mode == .standard)
    precondition(
      rawUpdate!.receipt(after: [:], stage2SHA256: "")["mode"] as? String == "macho-standard")
    // The raw image itself is never staged for enrollment.
    refuses(.wrongTarget, "a raw image instead of the boot object") {
      do {
        _ = try Stage1Reenrollment.verify(
          stage1: raw(path: "m1n1/boot.bin"), mode: .standard, chipID: t8103, espUUID: esp,
          stage2Path: "m1n1/boot.bin", receipt: receipt(stage1: rawStaged), stage2Bytes: 20 << 20)
      } catch is MachOBootObject.Invalid { throw Stage1ReenrollmentError.wrongTarget }
    }
    // A recorded raw installation is offered the unpadded object it stages.
    let offered = Stage1Reenrollment.pending(
      receipt: receipt(stage1: raw(path: "m1n1/boot.bin"), mode: "raw"),
      hasPendingInstallation: false, bootMode: "macho-standard", stage2Path: "m1n1/boot.bin",
      manifest: manifest(staged: rawStaged, mode: .standard, espPath: "m1n1/boot.bin"))
    precondition(offered?.mode == .standard)

    // The receipt changes only in what the new Stage 1 decides.
    let after = update!.receipt(after: enrolled, stage2SHA256: "stage2")
    precondition(after["stage1SHA256"] as? String == RecoveryDigest.sha256(staged))
    precondition(after["stage2Path"] as? String == confined)
    precondition(after["executeWindowSize"] as? UInt64 == ExecuteWindow.size)
    precondition(after["operation"] as? String == "/kept")
    precondition(after["recoveryAccountRequired"] as? Bool == true)
    var rawReceipt = receipt(stage1: rawStaged, mode: "raw")
    rawReceipt["executeWindowSize"] = 1
    precondition(
      rawUpdate!.receipt(after: rawReceipt, stage2SHA256: "")["executeWindowSize"] == nil)

    // An unchanged Stage 1 is a no-op: nothing is offered and nothing runs.
    let current = receipt(
      stage1: staged, stage2Path: confined, executeWindowSize: ExecuteWindow.size)
    precondition(
      Stage1Reenrollment.pending(
        receipt: current, hasPendingInstallation: false, bootMode: "macho", stage2Path: confined,
        manifest: manifest(staged: staged, espPath: confined)) == nil)
    let unchanged = try Stage1Reenrollment.verify(
      stage1: staged, mode: .macho, chipID: t8140, espUUID: esp, stage2Path: confined,
      receipt: current, stage2Bytes: nil)
    precondition(unchanged == nil)

    // An interruption after enrollment must not repeat policy or enrollment.
    var interrupted = current
    interrupted["stage1CleanupPending"] = true
    let cleanup = try Stage1Reenrollment.verify(
      stage1: staged, mode: .macho, chipID: t8140, espUUID: esp, stage2Path: confined,
      receipt: interrupted, stage2Bytes: 1 << 20)
    precondition(cleanup?.finishOnly == true)
    precondition(
      Stage1Reenrollment.pending(
        receipt: interrupted, hasPendingInstallation: false, bootMode: "macho",
        stage2Path: confined,
        manifest: manifest(staged: staged, espPath: confined)) == cleanup)
    var writes = [String]()
    try Stage1ReenrollmentRunner.run(
      finishOnly: cleanup!.finishOnly, stage: { fatalError() }, authorizePolicy: { fatalError() },
      enroll: { fatalError() }, record: { writes.append("record") },
      finish: { writes.append("finish") })
    precondition(writes == ["record", "finish"])
    precondition(
      cleanup!.receipt(after: interrupted, stage2SHA256: "stage2")["stage1CleanupPending"] == nil)
    interrupted["stage1SHA256"] = RecoveryDigest.sha256(earlier)
    let different = try Stage1Reenrollment.verify(
      stage1: staged, mode: .macho, chipID: t8140, espUUID: esp, stage2Path: confined,
      receipt: interrupted, stage2Bytes: 1 << 20)
    precondition(different?.finishOnly == false)

    // The same object recorded without the whole window was enrolled unpadded:
    // it is offered and enrolled again, padded, so a later Reset admits it.
    for window: UInt64? in [nil, 4 << 20] {
      let unpadded = receipt(stage1: staged, stage2Path: confined, executeWindowSize: window)
      precondition(
        Stage1Reenrollment.pending(
          receipt: unpadded, hasPendingInstallation: false, bootMode: "macho",
          stage2Path: confined, manifest: manifest(staged: staged, espPath: confined)) != nil)
      let again = try Stage1Reenrollment.verify(
        stage1: staged, mode: .macho, chipID: t8140, espUUID: esp, stage2Path: confined,
        receipt: unpadded, stage2Bytes: 1 << 20)
      precondition(again != nil)
    }

    // A mismatched or changed installation is refused before anything runs.
    for (receipt, interrupted, mode, manifest, why) in [
      (enrolled, true, "macho", manifest(staged: staged, espPath: confined), "setup unfinished"),
      (
        ["status": "pending"], false, "macho", manifest(staged: staged, espPath: confined),
        "no completed receipt"
      ),
      (enrolled, false, "raw", manifest(staged: staged, espPath: confined), "another mode"),
      (
        enrolled, false, "macho", manifest(staged: staged, espPath: "m1n1/boot.bin"),
        "a payload for another Stage 2"
      ),
    ] as [([String: Any], Bool, String, [String: Any], String)] {
      precondition(
        Stage1Reenrollment.pending(
          receipt: receipt, hasPendingInstallation: interrupted, bootMode: mode,
          stage2Path: confined, manifest: manifest) == nil, why)
    }
    refuses(.wrongMode, "a Mach-O Stage 1 on a raw chip") {
      _ = try Stage1Reenrollment.verify(
        stage1: staged, mode: .macho, chipID: t8103, espUUID: esp, stage2Path: confined,
        receipt: enrolled, stage2Bytes: 1 << 20)
    }
    refuses(.wrongTarget, "another installation's startup partition") {
      _ = try Stage1Reenrollment.verify(
        stage1: object(carrying: raw(uuid: "aaaaaaaa-1de6-4418-a00d-5b2d95884ad7", path: confined)),
        mode: .macho, chipID: t8140, espUUID: esp, stage2Path: confined, receipt: enrolled,
        stage2Bytes: 1 << 20)
    }
    refuses(.wrongTarget, "an unpadded object loading m1n1/boot.bin") {
      _ = try Stage1Reenrollment.verify(
        stage1: earlier, mode: .macho, chipID: t8140, espUUID: esp, stage2Path: "m1n1/boot.bin",
        receipt: receipt(stage1: staged), stage2Bytes: 1 << 20)
    }
    refuses(.missingStage2(path: confined), "an ESP without the confined Stage 2") {
      _ = try Stage1Reenrollment.verify(
        stage1: staged, mode: .macho, chipID: t8140, espUUID: esp, stage2Path: confined,
        receipt: enrolled, stage2Bytes: nil)
    }
    refuses(.missingStage2(path: confined), "a confined Stage 2 larger than aura's slot") {
      _ = try Stage1Reenrollment.verify(
        stage1: staged, mode: .macho, chipID: t8140, espUUID: esp, stage2Path: confined,
        receipt: enrolled, stage2Bytes: Int(ExecuteWindow.auraSlot) + 1)
    }
    do {
      _ = try Stage1Reenrollment.verify(
        stage1: object(carrying: Data(repeating: 1, count: 0x40)), mode: .macho, chipID: t8140,
        espUUID: esp, stage2Path: confined, receipt: enrolled, stage2Bytes: 1 << 20)
      preconditionFailure("accepted an object with no configuration")
    } catch is Stage1ReenrollmentError {}

    // An object that's too large is refused before it's read further.
    let huge = Data(count: Stage1Reenrollment.maximumBytes + 1)
    refuses(.tooLarge(bytes: huge.count), "an oversized object") {
      _ = try Stage1Reenrollment.verify(
        stage1: huge, mode: .macho, chipID: t8140, espUUID: esp, stage2Path: confined,
        receipt: enrolled, stage2Bytes: 1 << 20)
    }

    // Order, and an authorization failure: nothing is recorded or disarmed.
    struct Refused: Error {}
    for failing in ["stage", "authorizePolicy", "enroll", "record", ""] {
      var ran: [String] = []
      func step(_ name: String) throws {
        ran.append(name)
        if name == failing { throw Refused() }
      }
      do {
        try Stage1ReenrollmentRunner.run(
          stage: { try step("stage") }, authorizePolicy: { try step("authorizePolicy") },
          enroll: { try step("enroll") }, record: { try step("record") },
          finish: { try step("finish") })
        precondition(failing.isEmpty)
      } catch is Refused {}
      let order = ["stage", "authorizePolicy", "enroll", "record", "finish"]
      let expected =
        failing.isEmpty ? order : Array(order.prefix(order.firstIndex(of: failing)! + 1))
      precondition(ran == expected, "\(failing): \(ran)")
    }
    print("Stage 1 re-enrollment checks passed")
  }
}
