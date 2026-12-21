import Foundation

/// A Stage 1 the macOS installer staged in this installation's Recovery
/// payload. Recovery enrolls it or finishes an interrupted update. The
/// EFI partition, Stage 2 and Linux stay as they are.
struct Stage1Reenrollment: Equatable {
  let mode: AuraBootMode
  /// The staged object's hash, which the receipt records once it's enrolled.
  let stage1SHA256: String
  /// The ESP file it chainloads, from install-config.json.
  let stage2Path: String
  /// Set only when the receipt matches this object, path, mode and window.
  var finishOnly = false
}

enum Stage1ReenrollmentError: Error, Equatable, LocalizedError {
  case wrongMode
  case tooLarge(bytes: Int)
  case wrongTarget
  case missingStage2(path: String)
  case uncertainPolicy
  case trialPending
  case changedImage

  var errorDescription: String? {
    switch self {
    case .wrongMode:
      return
        "This Mac can't start from the startup software in this installation's files. Nothing was changed."
    case .tooLarge(let bytes):
      return
        "The new startup software is \((bytes + 999_999) / 1_000_000) MB, larger than Recovery accepts. Nothing was changed."
    case .wrongTarget:
      return
        "The new startup software doesn't load this installation's startup partition. Run Update Boot Loader in the Aurora installer again. Nothing was changed."
    case .missingStage2(let path):
      return
        "The startup partition has no \(path) for the new startup software to load. Start Linux and install its updates first. Nothing was changed."
    case .uncertainPolicy:
      return
        "Recovery can't preserve the enrolled startup keys and security policy. Keep the current startup software and check the installation record. Nothing was changed."
    case .trialPending:
      return
        "The startup partition still has a Stage 2 trial. Finish the update in Linux first. Nothing was changed."
    case .changedImage:
      return "A startup file changed or couldn't be verified. Recovery stopped the update."
    }
  }
}

extension Stage1Reenrollment {
  /// Matches the installer's limit for a Stage 1.
  static let maximumBytes = 64 << 20

  static func secureTemplate(_ manifest: [String: Any]) -> String? {
    (manifest["files"] as? [String: [String: Any]])?[AuraBootMode.ownerKeyStage1Path]?["sha256"]
      as? String
  }

  /// The staged Stage 1 when it isn't the enrolled one. Reads only records:
  /// the bytes are checked against the manifest before anything is enrolled.
  static func pending(
    receipt: [String: Any]?, hasPendingInstallation: Bool, bootMode: String, stage2Path: String,
    manifest: [String: Any]?
  ) -> Stage1Reenrollment? {
    guard !hasPendingInstallation, let receipt, receipt["status"] as? String == "installed",
      let mode = AuraBootMode(recorded: bootMode), let manifest,
      manifest["defaultMode"] as? String == bootMode,
      (manifest["modes"] as? [String: [String: Any]])?[bootMode]?["espPath"] as? String
        == stage2Path,
      let staged = (manifest["files"] as? [String: [String: Any]])?[mode.stage1Path]?["sha256"]
        as? String
    else { return nil }
    let enrolled =
      receipt["stage1SHA256"] as? String == staged && receipt["stage2Path"] as? String == stage2Path
      && Stage1KeyBlock.matchesOwnerTemplate(receipt: receipt, sha256: secureTemplate(manifest))
      && receipt["mode"] as? String == bootMode
      && receipt["executeWindowSize"] as? UInt64 == mode.executeWindowSize
    if enrolled && receipt["stage1CleanupPending"] as? Bool != true { return nil }
    return Stage1Reenrollment(
      mode: mode, stage1SHA256: staged, stage2Path: stage2Path, finishOnly: enrolled)
  }

  /// Checks the staged bytes before any boot policy change, returning nil when
  /// the receipt already records them. `stage2Bytes` is the size of the ESP file
  /// it loads, nil when there's none.
  static func verify(
    stage1: Data, mode: AuraBootMode, chipID: UInt64, espUUID: String, stage2Path: String,
    receipt: [String: Any], stage2Bytes: Int?, secureTemplateSHA256: String? = nil
  ) throws -> Stage1Reenrollment? {
    guard AuraBootMode.required(chipID: chipID) == mode else {
      throw Stage1ReenrollmentError.wrongMode
    }
    guard !stage1.isEmpty, stage1.count <= maximumBytes else {
      throw Stage1ReenrollmentError.tooLarge(bytes: stage1.count)
    }
    try MachOBootObject.check(stage1)
    guard let configuration = try? Stage1Configuration.read(stage1),
      configuration.espUUID.lowercased() == espUUID.lowercased(),
      configuration.stage2Path == stage2Path,
      stage2Path == AuraStage1Format.stage2Path(executeWindow: mode == .macho)
    else { throw Stage1ReenrollmentError.wrongTarget }
    let hash = RecoveryDigest.sha256(stage1)
    // A padded mode recorded without its window was enrolled before padding.
    let enrolled =
      receipt["stage1SHA256"] as? String == hash && receipt["stage2Path"] as? String == stage2Path
      && Stage1KeyBlock.matchesOwnerTemplate(receipt: receipt, sha256: secureTemplateSHA256)
      && receipt["mode"] as? String == mode.rawValue
      && receipt["executeWindowSize"] as? UInt64 == mode.executeWindowSize
    if enrolled && receipt["stage1CleanupPending"] as? Bool != true { return nil }
    let limit =
      mode == .macho ? Int(ExecuteWindow.auraSlot) : 64 << 20
    guard let stage2Bytes, stage2Bytes > 0, stage2Bytes <= limit else {
      throw Stage1ReenrollmentError.missingStage2(path: stage2Path)
    }
    return Stage1Reenrollment(
      mode: mode, stage1SHA256: hash, stage2Path: stage2Path, finishOnly: enrolled)
  }

  /// The receipt once this Stage 1 is enrolled; every other field is kept.
  func receipt(after receipt: [String: Any], stage2SHA256: String) -> [String: Any] {
    var updated = receipt
    updated.removeValue(forKey: "stage1CleanupPending")
    updated["mode"] = mode.rawValue
    updated["stage1SHA256"] = stage1SHA256
    updated["stage2Path"] = stage2Path
    updated["stage2SHA256"] = stage2SHA256
    if let window = mode.executeWindowSize {
      updated["executeWindowSize"] = window
    } else {
      updated.removeValue(forKey: "executeWindowSize")
    }
    return updated
  }
}

/// Record the inputs to kmutil separately from the distribution files used by
/// Reset. The key block comes from Recovery's copy of the previous object. ESP
/// files may prevent an update, but never select a key, policy or version.
enum Stage1Enrollment {
  static let unsafe = Stage1ReenrollmentError.uncertainPolicy
  static let changed = Stage1ReenrollmentError.changedImage

  static func previousOperation(_ receipt: [String: Any]) throws -> String {
    let name: String
    if let recorded = receipt["enrolledStage1Operation"] {
      guard let operation = recorded as? String else { throw unsafe }
      name = operation
    } else {
      // Original setup retained its actual kmutil input in operation-UUID.
      // A partial new receipt must never fall back to that older object.
      guard receipt["enrolledObjectSHA256"] == nil, receipt["enrolledStage1SHA256"] == nil,
        receipt["installedStage2SHA256"] == nil, receipt["stage1SignaturePolicy"] == nil,
        receipt["stage1MinimumSecurityVersion"] == nil, receipt["ownerStage1TemplateSHA256"] == nil,
        let path = receipt["operation"] as? String
      else { throw unsafe }
      name = URL(fileURLWithPath: path).lastPathComponent
      guard name.hasPrefix("operation-") else { throw unsafe }
    }
    guard let prefix = ["operation-", "stage1-update-"].first(where: { name.hasPrefix($0) }),
      let uuid = UUID(uuidString: String(name.dropFirst(prefix.count))),
      name == prefix + uuid.uuidString
    else { throw unsafe }
    return name
  }

  /// Map only a root-owned, protected, bounded regular file in a protected
  /// operation directory. A padded Stage 1 may contain a 146 MiB sparse hole.
  static func object(in operation: URL) throws -> Data {
    let directory = open(operation.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { throw unsafe }
    defer { close(directory) }
    var info = stat()
    guard fstat(directory, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0
    else { throw unsafe }
    let fd = openat(directory, "stage1", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw unsafe }
    defer { close(fd) }
    guard fstat(fd, &info) == 0, info.st_uid == 0, info.st_mode & 0o022 == 0,
      info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
      info.st_size <= Stage1Reenrollment.maximumBytes + Int(ExecuteWindow.codeSize())
    else { throw unsafe }
    let mapped: UnsafeMutableRawPointer? = mmap(
      nil, Int(info.st_size), PROT_READ, MAP_PRIVATE, fd, 0)
    guard let address = mapped, address != MAP_FAILED else { throw unsafe }
    return Data(bytesNoCopy: address, count: Int(info.st_size), deallocator: .unmap)
  }

  /// No symlink traversal or unbounded reads from the distribution's ESP.
  /// A spent marker, or a candidate left without its marker, still requires
  /// the distribution to resolve the trial.
  static func stage2Digest(esp: URL, mode: AuraBootMode) throws -> String {
    let path = AuraStage1Format.stage2Path(executeWindow: mode == .macho)
    let missing = Stage1ReenrollmentError.missingStage2(path: path)
    let root = open(esp.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard root >= 0 else { throw missing }
    defer { close(root) }
    let directory = openat(root, "m1n1", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { throw missing }
    defer { close(directory) }
    var info = stat()
    let name = URL(fileURLWithPath: path).lastPathComponent
    for (parent, file) in [
      (root, "aura-try"), (directory, name + ".next"), (directory, name + ".next.json"),
    ] {
      guard fstatat(parent, file, &info, AT_SYMLINK_NOFOLLOW) < 0, errno == ENOENT else {
        throw Stage1ReenrollmentError.trialPending
      }
    }
    let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw missing }
    defer { close(fd) }
    let limit = mode == .macho ? Int(ExecuteWindow.auraSlot) : Stage1Reenrollment.maximumBytes
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size > 0, info.st_size <= limit
    else { throw missing }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    var bytes = Data()
    while let block = try handle.read(upToCount: min(1 << 20, Int(info.st_size) + 1 - bytes.count)),
      !block.isEmpty
    {
      bytes.append(block)
      guard bytes.count <= info.st_size else { throw changed }
    }
    guard bytes.count == info.st_size else { throw changed }
    return RecoveryDigest.sha256(bytes)
  }

  static func preservingOwner(
    _ candidate: Data, previous: Data, receipt: [String: Any], expectedKeys: [Data],
    installedStage2: String, requestedEnforcement: Bool
  ) throws -> Data {
    _ = try previousOperation(receipt)
    _ = try MachOBootObject.layout(
      previous.prefix(1 << 20), fileSize: UInt64(previous.count))
    try MachOBootObject.check(candidate)
    guard let policy = try Stage1KeyBlock.read(previous), policy.keys == expectedKeys,
      policy.minimumSecurityVersion > 0, !expectedKeys.isEmpty,
      let original = try? Stage1Configuration.read(previous),
      let target = try? Stage1Configuration.read(candidate),
      original.espUUID.lowercased() == target.espUUID.lowercased(),
      original.stage2Path == target.stage2Path,
      original.stage2Path == receipt["stage2Path"] as? String,
      !requestedEnforcement || policy.enforce
    else { throw unsafe }
    if let preference = receipt["secureBootEnforce"] {
      guard preference as? String == (policy.enforce ? "on" : "off") else { throw unsafe }
    }
    if receipt["enrolledStage1Operation"] != nil {
      guard receipt["enrolledObjectSHA256"] as? String == RecoveryDigest.sha256(previous),
        receipt["stage1SignaturePolicy"] as? String == (policy.enforce ? "enforce" : "audit"),
        receipt["stage1MinimumSecurityVersion"] as? String == String(policy.minimumSecurityVersion),
        validDigest(receipt["enrolledStage1SHA256"]), validDigest(receipt["installedStage2SHA256"])
      else { throw unsafe }
    }
    // Recovery cannot certify a new signed Stage 2 on older systems. Preserve
    // enforcement only for the same owner-only chain Recovery enrolled.
    if policy.enforce {
      guard receipt["startupKeys"] as? String == "owner",
        receipt["enrolledStage1Operation"] != nil, expectedKeys.count == 1,
        receipt["installedStage2SHA256"] as? String == installedStage2
      else { throw unsafe }
    }
    if let prefilled = try Stage1KeyBlock.read(candidate), prefilled != policy { throw unsafe }
    let updated = try Stage1KeyBlock.filled(
      candidate, keys: policy.keys, minimumSecurityVersion: policy.minimumSecurityVersion,
      enforce: policy.enforce)
    guard try Stage1KeyBlock.read(updated) == policy else { throw unsafe }
    return updated
  }

  private static func validDigest(_ field: Any?) -> Bool {
    guard let value = field as? String else { return false }
    return value.utf8.count == 64 && value.allSatisfy { $0.isHexDigit && !$0.isUppercase }
  }

  /// Reset normally restores the factory Stage 2. It cannot replace an
  /// enforcing owner's image with a distribution copy signed by another key.
  static func requireRestorableStage2(receipt: [String: Any], sha256: String) throws {
    if let choice = receipt["secureBootEnforce"], choice as? String != "off" {
      guard choice as? String == "on", receipt["stage1SignaturePolicy"] as? String == "enforce"
      else { throw unsafe }
    }
    guard let policy = receipt["stage1SignaturePolicy"], policy as? String != "audit" else {
      return
    }
    guard policy as? String == "enforce", receipt["startupKeys"] as? String == "owner",
      validDigest(sha256), receipt["installedStage2SHA256"] as? String == sha256
    else { throw unsafe }
  }

  static func fields(
    image: Data, object: Data, mode: AuraBootMode, operation: String, installedStage2: String,
    owner: Bool
  ) throws -> [String: String] {
    guard validDigest(installedStage2) else { throw changed }
    if let window = mode.executeWindowSize {
      let expansion = try MachOBootObject.expandExecuteWindow(image, window: window)
      guard object.count == expansion.size, object.prefix(expansion.head.count) == expansion.head,
        object.suffix(expansion.tail.count) == expansion.tail
      else { throw changed }
      let zeros = Data(count: 1 << 20)
      var offset = expansion.head.count
      let end = offset + Int(expansion.padding)
      while offset < end {
        let count = min(zeros.count, end - offset)
        guard object[offset..<(offset + count)] == zeros.prefix(count) else { throw changed }
        offset += count
      }
    } else if object != image {
      throw changed
    }
    var fields = [
      "enrolledStage1SHA256": RecoveryDigest.sha256(image),
      "enrolledObjectSHA256": RecoveryDigest.sha256(object),
      "installedStage2SHA256": installedStage2,
    ]
    if owner {
      guard let block = try Stage1KeyBlock.read(image) else { throw unsafe }
      fields["enrolledStage1Operation"] = operation
      fields["stage1SignaturePolicy"] = block.enforce ? "enforce" : "audit"
      fields["stage1MinimumSecurityVersion"] = String(block.minimumSecurityVersion)
    }
    return fields
  }
}

/// Commands and writes are injected so the order can be tested without bputil,
/// kmutil or a live volume. Nothing is recorded unless enrollment succeeded; a
/// kmutil that stopped leaves the receipt as it was, so the next attempt
/// enrolls again.
enum Stage1ReenrollmentRunner {
  static func run(
    finishOnly: Bool = false,
    stage: () throws -> Void, revalidate: () throws -> Void = {},
    authorizePolicy: () throws -> Void, enroll: () throws -> Void,
    record: () throws -> Void, finish: () throws -> Void
  ) throws {
    if !finishOnly {
      try stage()
      try revalidate()
      try authorizePolicy()
      try revalidate()
      try enroll()
    }
    try record()
    try finish()
  }
}
