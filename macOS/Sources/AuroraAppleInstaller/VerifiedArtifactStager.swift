import CryptoKit
import Darwin
import Foundation

public struct PinnedArtifactPart: Equatable, Sendable {
  public let sourceURL: URL
  public let fileName: String
  public let expectedDigest: String
  public let expectedSizeBytes: UInt64

  public init(
    sourceURL: URL,
    fileName: String,
    expectedDigest: String,
    expectedSizeBytes: UInt64
  ) throws {
    guard sourceURL.scheme == "https",
      sourceURL.host?.isEmpty == false,
      sourceURL.user == nil,
      sourceURL.password == nil,
      sourceURL.fragment == nil
    else {
      throw ArtifactStageError.invalidSourceURL
    }
    guard PinnedInstallerArtifact.isSafeFileName(fileName) else {
      throw ArtifactStageError.invalidFileName
    }
    guard SHA256Digest(rawValue: expectedDigest) != nil else {
      throw ArtifactStageError.invalidDigest
    }
    guard expectedSizeBytes > 0 else {
      throw ArtifactStageError.invalidExpectedSize
    }

    self.sourceURL = sourceURL
    self.fileName = fileName
    self.expectedDigest = expectedDigest
    self.expectedSizeBytes = expectedSizeBytes
  }
}

public struct PinnedInstallerArtifact: Equatable, Sendable {
  public static let maximumPartCount = 16

  public let role: String
  public let sourceURL: URL
  public let fileName: String
  public let expectedDigest: String
  public let expectedSizeBytes: UInt64
  public let parts: [PinnedArtifactPart]

  public init(
    role: String,
    sourceURL: URL,
    fileName: String,
    expectedDigest: String,
    expectedSizeBytes: UInt64,
    parts: [PinnedArtifactPart] = []
  ) throws {
    guard !role.isEmpty, role.utf8.count <= 64 else {
      throw ArtifactStageError.invalidRole
    }
    guard sourceURL.scheme == "https",
      sourceURL.host?.isEmpty == false,
      sourceURL.user == nil,
      sourceURL.password == nil,
      sourceURL.fragment == nil
    else {
      throw ArtifactStageError.invalidSourceURL
    }
    guard Self.isSafeFileName(fileName) else {
      throw ArtifactStageError.invalidFileName
    }
    guard SHA256Digest(rawValue: expectedDigest) != nil else {
      throw ArtifactStageError.invalidDigest
    }
    guard expectedSizeBytes > 0 else {
      throw ArtifactStageError.invalidExpectedSize
    }
    if !parts.isEmpty {
      try Self.validate(
        parts: parts,
        wholeFileName: fileName,
        wholeSizeBytes: expectedSizeBytes
      )
    }

    self.role = role
    self.sourceURL = sourceURL
    self.fileName = fileName
    self.expectedDigest = expectedDigest
    self.expectedSizeBytes = expectedSizeBytes
    self.parts = parts
  }

  private static func validate(
    parts: [PinnedArtifactPart],
    wholeFileName: String,
    wholeSizeBytes: UInt64
  ) throws {
    guard (2...maximumPartCount).contains(parts.count) else {
      throw ArtifactStageError.invalidPartCount(parts.count)
    }

    var seenFileNames = Set<String>()
    var declaredBytes: UInt64 = 0
    for part in parts {
      guard part.fileName != wholeFileName else {
        throw ArtifactStageError.invalidPartFileName(part.fileName)
      }
      guard seenFileNames.insert(part.fileName).inserted else {
        throw ArtifactStageError.invalidPartFileName(part.fileName)
      }
      let sum = declaredBytes.addingReportingOverflow(part.expectedSizeBytes)
      guard !sum.overflow else {
        throw ArtifactStageError.partSizeSumMismatch(
          expected: wholeSizeBytes,
          actual: UInt64.max
        )
      }
      declaredBytes = sum.partialValue
    }
    guard declaredBytes == wholeSizeBytes else {
      throw ArtifactStageError.partSizeSumMismatch(
        expected: wholeSizeBytes,
        actual: declaredBytes
      )
    }
  }

  static func isSafeFileName(_ value: String) -> Bool {
    !value.isEmpty
      && value != "."
      && value != ".."
      && value.utf8.count <= 255
      && !value.utf8.contains(0)
      && !value.utf8.contains(UInt8(ascii: "/"))
      && !value.utf8.contains(UInt8(ascii: "\\"))
      && (value as NSString).lastPathComponent == value
  }

}

public struct StagedInstallerArtifact: Equatable, Sendable {
  public let artifact: PinnedInstallerArtifact
  public let fileURL: URL
  public let reusedExistingFile: Bool
  public let materialization: ArtifactMaterialization

  public init(
    artifact: PinnedInstallerArtifact,
    fileURL: URL,
    reusedExistingFile: Bool,
    materialization: ArtifactMaterialization? = nil
  ) {
    self.artifact = artifact
    self.fileURL = fileURL
    self.reusedExistingFile = reusedExistingFile
    self.materialization =
      materialization
      ?? (reusedExistingFile ? .reusedExistingFile : .atomicRename)
  }
}

public enum ArtifactMaterialization: String, Equatable, Sendable {
  case reusedExistingFile
  case atomicRename
  case verifiedCopyFallback
  case assembledFromParts
}

public struct ArtifactStagingProgress: Equatable, Sendable {
  public enum Phase: String, Equatable, Sendable {
    case downloading
    case assembling
    case verified
  }

  public let role: String
  public let fileName: String
  public let phase: Phase
  public let partIndex: Int?
  public let partCount: Int?
  public let bytesCompleted: UInt64
  public let totalBytes: UInt64

  public init(
    role: String,
    fileName: String,
    phase: Phase,
    partIndex: Int? = nil,
    partCount: Int? = nil,
    bytesCompleted: UInt64,
    totalBytes: UInt64
  ) {
    self.role = role
    self.fileName = fileName
    self.phase = phase
    self.partIndex = partIndex
    self.partCount = partCount
    self.bytesCompleted = bytesCompleted
    self.totalBytes = totalBytes
  }
}

public typealias ArtifactStagingProgressHandler =
  @Sendable (
    ArtifactStagingProgress
  ) -> Void

public enum ArtifactStageError: Error, Equatable, Sendable {
  case invalidRole
  case invalidSourceURL
  case invalidFileName
  case invalidDigest
  case invalidExpectedSize
  case invalidPartCount(Int)
  case invalidPartFileName(String)
  case partSizeSumMismatch(expected: UInt64, actual: UInt64)
  case unsafeStagingDirectory
  case unsafeStagedFile(String)
  case unexpectedHTTPStatus(Int)
  case sizeMismatch(expected: UInt64, actual: UInt64)
  case digestMismatch(expected: String, actual: String)
  case destinationConflict(String)
  case bundledArtifactMissing(String)
}

/// Stages pinned artifacts into a private directory, accepting bytes only when
/// the whole-file size and digest match the signed catalog.
///
/// Multi-part payloads download up to `partsInFlight` parts at a time. Each
/// transfer hashes bytes as they arrive into a private staging file, avoiding a
/// second read-back pass for per-part verification. Verified parts stream in
/// order into a single pending file on a background queue while later parts
/// download, and the whole-file SHA-256 is computed in the same pass. Assembly
/// needs about twice the payload size on disk until the parts are deleted. A
/// verified part is kept until the payload is assembled, and an interrupted
/// part resumes from the bytes it already received when the server allows it.
public struct VerifiedArtifactStager: Sendable {
  /// Each part is its own transfer, so several share a link that one
  /// connection can't fill.
  static let partsInFlight = 3

  /// Where an interrupted download keeps what its transfer needs to resume.
  static func resumeDataName(for fileName: String) -> String {
    fileName + ".resume"
  }

  /// Disk room required while a payload is assembled from parts (payload plus
  /// the pending concatenation) before the parts are deleted.
  public static func requiredFreeBytes(forPayloadSize size: UInt64) -> UInt64 {
    let (doubled, overflow) = size.multipliedReportingOverflow(by: 2)
    return overflow ? UInt64.max : doubled
  }

  /// Resume check: verified parts already occupy space, so only the remaining
  /// payload bytes plus assembly headroom are required — never 2× again.
  public static func requiredFreeBytes(
    forPayloadSize size: UInt64,
    alreadyOnDisk: UInt64
  ) -> UInt64 {
    let total = requiredFreeBytes(forPayloadSize: size)
    return total > alreadyOnDisk ? total - alreadyOnDisk : 0
  }

  fileprivate static let chunkBytes = 4 << 20

  private let downloader: any ArtifactDownloading
  private let promoter: AtomicArtifactFilePromoter
  private let bundledArtifactDirectory: URL?
  private let requiresBundledArtifacts: Bool
  private let localPayloadDirectory: URL?

  public init() {
    downloader = ProgressReportingArtifactDownloader()
    promoter = AtomicArtifactFilePromoter()
    bundledArtifactDirectory = Bundle.main.resourceURL?.appendingPathComponent("Artifacts")
    requiresBundledArtifacts =
      Bundle.main.object(forInfoDictionaryKey: "AuroraOfflineBundle") as? Bool == true
    localPayloadDirectory = InstallerLocalPayloadPolicy.directory()
  }

  init(
    downloader: any ArtifactDownloading,
    promoter: AtomicArtifactFilePromoter = AtomicArtifactFilePromoter(),
    bundledArtifactDirectory: URL? = nil,
    requiresBundledArtifacts: Bool = false,
    localPayloadDirectory: URL? = nil
  ) {
    self.downloader = downloader
    self.promoter = promoter
    self.bundledArtifactDirectory = bundledArtifactDirectory
    self.requiresBundledArtifacts = requiresBundledArtifacts
    self.localPayloadDirectory = localPayloadDirectory.flatMap {
      InstallerLocalPayloadPolicy.directory(requested: $0)
    }
  }

  public func matches(_ artifact: PinnedInstallerArtifact, at fileURL: URL) -> Bool {
    (try? verify(artifact, at: fileURL)) != nil
  }

  public func requiresNetwork(for artifact: PinnedInstallerArtifact) -> Bool {
    !requiresBundledArtifacts && localSource(for: artifact) == nil
      && bundledSource(for: artifact) == nil
  }

  private func localSource(for artifact: PinnedInstallerArtifact) -> URL? {
    guard let directory = localPayloadDirectory,
      artifact.role == "payload" || artifact.role == "metadata"
    else { return nil }
    // Digest directories let profiles with the same metadata filename coexist.
    return directory.appendingPathComponent(String(artifact.expectedDigest.dropFirst(7)))
      .appendingPathComponent(artifact.fileName)
  }

  private func bundledSource(for artifact: PinnedInstallerArtifact) -> URL? {
    guard let source = bundledArtifactDirectory?.appendingPathComponent(artifact.fileName),
      FileManager.default.fileExists(atPath: source.path)
    else { return nil }
    return source
  }

  public func stage(
    _ artifact: PinnedInstallerArtifact,
    in stagingDirectory: URL,
    progress: ArtifactStagingProgressHandler? = nil
  ) async throws -> StagedInstallerArtifact {
    guard let log = InstallerDownloadLog.begin(artifact) else {
      return try await stage(artifact, in: stagingDirectory, progress: progress, log: nil)
    }
    do {
      let staged = try await stage(
        artifact, in: stagingDirectory, progress: log.observing(progress), log: log)
      // A reused or bundled file has already said so; this ends a download.
      log.verified()
      return staged
    } catch {
      log.failed(error)
      throw error
    }
  }

  private func stage(
    _ artifact: PinnedInstallerArtifact,
    in stagingDirectory: URL,
    progress: ArtifactStagingProgressHandler?,
    log: InstallerDownloadLog?
  ) async throws -> StagedInstallerArtifact {
    let fileManager = FileManager.default
    try ensureSafeDirectory(stagingDirectory, fileManager: fileManager)
    let destination = stagingDirectory.appendingPathComponent(
      artifact.fileName,
      isDirectory: false
    )

    if fileManager.fileExists(atPath: destination.path) {
      do {
        try verify(artifact, at: destination)
      } catch {
        throw ArtifactStageError.destinationConflict(artifact.fileName)
      }
      removeParts(of: artifact, in: stagingDirectory, fileManager: fileManager)
      log?.reused()
      report(
        progress,
        artifact: artifact,
        phase: .verified,
        bytesCompleted: artifact.expectedSizeBytes
      )
      return StagedInstallerArtifact(
        artifact: artifact,
        fileURL: destination,
        reusedExistingFile: true,
        materialization: .reusedExistingFile
      )
    }

    if let source = localSource(for: artifact) ?? bundledSource(for: artifact) {
      // Untrusted local files and bundled artifacts use the same authenticated
      // whole-file digest and size as a download. Recheck the staged copy too.
      try verify(artifact, at: source)
      try Task.checkCancellation()
      let pending = stagingDirectory.appendingPathComponent(".pending-\(UUID().uuidString)")
      defer { try? fileManager.removeItem(at: pending) }
      try fileManager.copyItem(at: source, to: pending)
      try verify(artifact, at: pending)
      try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pending.path)
      try Task.checkCancellation()
      try fileManager.moveItem(at: pending, to: destination)
      removeParts(of: artifact, in: stagingDirectory, fileManager: fileManager)
      log?.copiedFromBundle()
      report(
        progress, artifact: artifact, phase: .verified, bytesCompleted: artifact.expectedSizeBytes)
      return StagedInstallerArtifact(
        artifact: artifact, fileURL: destination, reusedExistingFile: false,
        materialization: .verifiedCopyFallback
      )
    }

    guard !requiresBundledArtifacts else {
      throw ArtifactStageError.bundledArtifactMissing(artifact.fileName)
    }

    guard !artifact.parts.isEmpty else {
      log?.downloading(from: artifact.sourceURL)
      let onBytes = byteHandler(
        progress,
        artifact: artifact,
        partIndex: nil,
        partSizeBytes: artifact.expectedSizeBytes,
        completedBytes: 0
      )
      let staged = try await stageSingle(
        url: artifact.sourceURL,
        fileName: artifact.fileName,
        expectedDigest: artifact.expectedDigest,
        expectedSizeBytes: artifact.expectedSizeBytes,
        in: stagingDirectory,
        onBytes: onBytes
      )
      report(
        progress,
        artifact: artifact,
        phase: .verified,
        bytesCompleted: artifact.expectedSizeBytes
      )
      return StagedInstallerArtifact(
        artifact: artifact,
        fileURL: staged.fileURL,
        reusedExistingFile: staged.reused,
        materialization: staged.materialization
      )
    }

    return try await stageParts(
      artifact,
      in: stagingDirectory,
      destination: destination,
      progress: progress,
      log: log
    )
  }

  private func stageParts(
    _ artifact: PinnedInstallerArtifact,
    in stagingDirectory: URL,
    destination: URL,
    progress: ArtifactStagingProgressHandler?,
    log: InstallerDownloadLog?
  ) async throws -> StagedInstallerArtifact {
    let fileManager = FileManager.default
    let parts = artifact.parts
    let received = PartProgress(sizes: parts.map(\.expectedSizeBytes))
    var stagedParts = [URL?](repeating: nil, count: parts.count)
    // A part already in the staging folder must match before anything
    // downloads; a conflicting one fails closed.
    for (index, part) in parts.enumerated() {
      let existing = stagingDirectory.appendingPathComponent(part.fileName, isDirectory: false)
      guard fileManager.fileExists(atPath: existing.path) else { continue }
      do {
        try verify(
          fileName: part.fileName, expectedDigest: part.expectedDigest,
          expectedSizeBytes: part.expectedSizeBytes, at: existing)
      } catch {
        throw ArtifactStageError.destinationConflict(part.fileName)
      }
      stagedParts[index] = existing
      received.update(index, part.expectedSizeBytes) { completed in
        progress?(
          Self.progressEvent(
            artifact, phase: .downloading, partIndex: index, bytesCompleted: completed))
      }
    }
    let missing = parts.indices.filter { stagedParts[$0] == nil }
    log?.downloading(
      from: artifact.sourceURL, parts: parts.count, kept: parts.count - missing.count)
    let pending = stagingDirectory.appendingPathComponent(
      ".pending-\(UUID().uuidString.lowercased())", isDirectory: false)
    defer { try? fileManager.removeItem(at: pending) }
    let backgroundAssembler = BackgroundPartAssembler(pending: pending)
    var nextToEnqueue = 0
    func enqueueVerifiedPrefix() {
      while nextToEnqueue < stagedParts.count, let part = stagedParts[nextToEnqueue] {
        backgroundAssembler.enqueue(part)
        nextToEnqueue += 1
      }
    }
    // A failed part stops new parts from starting, but the ones in flight
    // finish, so a retry keeps every part that was verified.
    var failure: (any Error)?
    await withThrowingTaskGroup(of: (Int, URL).self) { group in
      var next = 0
      func start() {
        let index = missing[next]
        let part = parts[index]
        next += 1
        log?.part(index, of: parts.count, from: part.sourceURL, bytes: part.expectedSizeBytes)
        let onBytes: ArtifactByteProgressHandler? = progress.map { handler in
          let report: ArtifactByteProgressHandler = { bytes in
            received.update(index, bytes) { total in
              handler(
                Self.progressEvent(
                  artifact, phase: .downloading, partIndex: index, bytesCompleted: total))
            }
          }
          return report
        }
        group.addTask {
          func stagePart() async throws -> URL {
            try Task.checkCancellation()
            return try await self.stageSingle(
              url: part.sourceURL,
              fileName: part.fileName,
              expectedDigest: part.expectedDigest,
              expectedSizeBytes: part.expectedSizeBytes,
              in: stagingDirectory,
              onBytes: onBytes
            ).fileURL
          }

          do {
            return (index, try await stagePart())
          } catch ArtifactStageError.sizeMismatch(let expected, let actual)
            where expected == part.expectedSizeBytes && actual < expected
          {
            // A transfer can finish early without a network error. Give just
            // this part one more attempt in the same download slot.
            return (index, try await stagePart())
          }
        }
      }
      while next < min(Self.partsInFlight, missing.count) { start() }
      enqueueVerifiedPrefix()
      while let result = await group.nextResult() {
        switch result {
        case .success(let (index, fileURL)):
          stagedParts[index] = fileURL
          received.update(index, parts[index].expectedSizeBytes) { completed in
            progress?(
              Self.progressEvent(
                artifact, phase: .downloading, partIndex: index, bytesCompleted: completed))
          }
          if failure == nil {
            if next < missing.count { start() }
            enqueueVerifiedPrefix()
          }
        case .failure(let error):
          if failure == nil {
            failure = error
            backgroundAssembler.cancel()
          }
        }
      }
    }
    if let failure {
      backgroundAssembler.cancel()
      await backgroundAssembler.drain()
      throw failure
    }
    if Task.isCancelled {
      backgroundAssembler.cancel()
      await backgroundAssembler.drain()
      throw CancellationError()
    }
    guard nextToEnqueue == parts.count else {
      backgroundAssembler.cancel()
      await backgroundAssembler.drain()
      throw CancellationError()
    }
    let completedBytes = parts.reduce(UInt64(0)) { $0 + $1.expectedSizeBytes }

    report(
      progress,
      artifact: artifact,
      phase: .assembling,
      bytesCompleted: completedBytes
    )

    try await InstallerPerformance.measuring("artifact_assemble", bytes: artifact.expectedSizeBytes)
    {
      try await withTaskCancellationHandler {
        try await backgroundAssembler.finish(
          expectedDigest: artifact.expectedDigest, expectedSizeBytes: artifact.expectedSizeBytes)
      } onCancel: {
        backgroundAssembler.cancel()
      }
    }

    do {
      try fileManager.moveItem(at: pending, to: destination)
    } catch {
      guard fileManager.fileExists(atPath: destination.path) else {
        throw error
      }
      do {
        try verify(artifact, at: destination)
      } catch {
        throw ArtifactStageError.destinationConflict(artifact.fileName)
      }
    }

    removeParts(of: artifact, in: stagingDirectory, fileManager: fileManager)
    report(
      progress,
      artifact: artifact,
      phase: .verified,
      bytesCompleted: artifact.expectedSizeBytes
    )

    return StagedInstallerArtifact(
      artifact: artifact,
      fileURL: destination,
      reusedExistingFile: false,
      materialization: .assembledFromParts
    )
  }

  private func stageSingle(
    url: URL,
    fileName: String,
    expectedDigest: String,
    expectedSizeBytes: UInt64,
    in stagingDirectory: URL,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> (
    fileURL: URL, materialization: ArtifactMaterialization, reused: Bool
  ) {
    let fileManager = FileManager.default
    let destination = stagingDirectory.appendingPathComponent(
      fileName,
      isDirectory: false
    )

    if fileManager.fileExists(atPath: destination.path) {
      do {
        try verify(
          fileName: fileName,
          expectedDigest: expectedDigest,
          expectedSizeBytes: expectedSizeBytes,
          at: destination
        )
      } catch {
        throw ArtifactStageError.destinationConflict(fileName)
      }
      return (destination, .reusedExistingFile, true)
    }

    let downloaded = try await InstallerPerformance.measuring(
      "artifact_transfer", bytes: expectedSizeBytes
    ) {
      try await downloader.downloadVerifiedStream(
        from: url,
        expectedSizeBytes: expectedSizeBytes,
        resumeData: stagingDirectory.appendingPathComponent(
          Self.resumeDataName(for: fileName), isDirectory: false),
        onBytes: onBytes
      )
    }
    defer { try? fileManager.removeItem(at: downloaded.fileURL) }

    let pending = stagingDirectory.appendingPathComponent(
      ".pending-\(UUID().uuidString.lowercased())",
      isDirectory: false
    )
    defer { try? fileManager.removeItem(at: pending) }

    let materialization = try InstallerPerformance.measure(
      "artifact_materialize", bytes: expectedSizeBytes
    ) {
      try promoter.promote(source: downloaded.fileURL, pending: pending)
    }
    try InstallerPerformance.measure("artifact_verify", bytes: expectedSizeBytes) {
      if materialization == .atomicRename,
        let streamedDigest = downloaded.streamedDigest,
        let streamedSize = downloaded.streamedSizeBytes
      {
        try verifyStreamed(
          fileName: fileName,
          expectedDigest: expectedDigest,
          expectedSizeBytes: expectedSizeBytes,
          streamedDigest: streamedDigest,
          streamedSizeBytes: streamedSize,
          at: pending
        )
      } else {
        try verify(
          fileName: fileName,
          expectedDigest: expectedDigest,
          expectedSizeBytes: expectedSizeBytes,
          at: pending
        )
      }
    }

    do {
      try fileManager.moveItem(at: pending, to: destination)
    } catch {
      guard fileManager.fileExists(atPath: destination.path) else {
        throw error
      }
      do {
        try verify(
          fileName: fileName,
          expectedDigest: expectedDigest,
          expectedSizeBytes: expectedSizeBytes,
          at: destination
        )
      } catch {
        throw ArtifactStageError.destinationConflict(fileName)
      }
    }

    return (destination, materialization, false)
  }

  private final class PartAssembler {
    private var outFD: Int32
    private let scratch: UnsafeMutableRawPointer
    private var hasher = SHA256()
    private var size: UInt64 = 0

    init(pending: URL) throws {
      guard
        FileManager.default.createFile(
          atPath: pending.path, contents: nil, attributes: [.posixPermissions: 0o600])
      else { throw ArtifactStageError.unsafeStagedFile(pending.lastPathComponent) }
      let fd = open(pending.path, O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else {
        throw ArtifactStageError.unsafeStagedFile(pending.lastPathComponent)
      }
      outFD = fd
      scratch = UnsafeMutableRawPointer.allocate(
        byteCount: VerifiedArtifactStager.chunkBytes, alignment: 4096)
    }

    deinit {
      if outFD >= 0 { close(outFD) }
      scratch.deallocate()
    }

    func append(_ part: URL, isCancelled: () -> Bool = { false }) throws {
      let inFD = open(part.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      guard inFD >= 0 else {
        throw ArtifactStageError.unsafeStagedFile(part.lastPathComponent)
      }
      defer { close(inFD) }
      while true {
        if isCancelled() || Task.isCancelled { throw CancellationError() }
        let readCount = read(inFD, scratch, VerifiedArtifactStager.chunkBytes)
        if readCount < 0 && errno == EINTR { continue }
        guard readCount >= 0 else {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if readCount == 0 { break }
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: scratch, count: readCount))
        var written = 0
        while written < readCount {
          if isCancelled() || Task.isCancelled { throw CancellationError() }
          let count = write(outFD, scratch.advanced(by: written), readCount - written)
          if count < 0 && errno == EINTR { continue }
          guard count > 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
          }
          written += count
        }
        let total = size.addingReportingOverflow(UInt64(readCount))
        guard !total.overflow else { throw ArtifactStageError.invalidExpectedSize }
        size = total.partialValue
      }
    }

    func closeOutput() {
      if outFD >= 0 {
        let fd = outFD
        outFD = -1
        _ = close(fd)
      }
    }

    func finish(expectedDigest: String, expectedSizeBytes: UInt64) throws {
      if outFD >= 0 {
        let fd = outFD
        outFD = -1
        if close(fd) != 0 {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
      }
      guard size == expectedSizeBytes else {
        throw ArtifactStageError.sizeMismatch(expected: expectedSizeBytes, actual: size)
      }
      let digest = SHA256Digest.prefixedHex(hasher.finalize())
      guard digest == expectedDigest else {
        throw ArtifactStageError.digestMismatch(expected: expectedDigest, actual: digest)
      }
    }
  }

  /// Appends verified parts in order on a dedicated serial queue so disk I/O
  /// and whole-file hashing never stall starting the next part download.
  private final class BackgroundPartAssembler: @unchecked Sendable {
    private let queue = DispatchQueue(
      label: "org.aurorasilicon.installer.part-assembler", qos: .userInitiated)
    private let lock = NSLock()
    private let pending: URL
    private var assembler: PartAssembler?
    private var failure: (any Error)?
    private var cancelled = false

    init(pending: URL) {
      self.pending = pending
    }

    func enqueue(_ part: URL) {
      queue.async { [self] in
        let skip = lock.withLock { cancelled || failure != nil }
        guard !skip else { return }
        do {
          let output = try assembler ?? PartAssembler(pending: pending)
          assembler = output
          try output.append(part) { [self] in
            lock.withLock { cancelled }
          }
        } catch {
          // A write error still leaves the downloaded, verified parts for retry.
          assembler?.closeOutput()
          lock.withLock {
            if failure == nil { failure = error }
          }
        }
      }
    }

    func cancel() {
      lock.withLock { cancelled = true }
    }

    func drain() async {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        queue.async { [self] in
          assembler?.closeOutput()
          assembler = nil
          continuation.resume()
        }
      }
    }

    func finish(expectedDigest: String, expectedSizeBytes: UInt64) async throws {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        queue.async { [self] in
          do {
            if let error = lock.withLock({ failure }) {
              assembler?.closeOutput()
              assembler = nil
              throw error
            }
            if lock.withLock({ cancelled }) {
              assembler?.closeOutput()
              assembler = nil
              throw CancellationError()
            }
            guard let output = assembler else { throw CancellationError() }
            assembler = nil
            try output.finish(
              expectedDigest: expectedDigest, expectedSizeBytes: expectedSizeBytes)
            continuation.resume()
          } catch {
            continuation.resume(throwing: error)
          }
        }
      }
    }
  }

  private func removeParts(
    of artifact: PinnedInstallerArtifact,
    in stagingDirectory: URL,
    fileManager: FileManager
  ) {
    for part in artifact.parts {
      try? fileManager.removeItem(
        at: stagingDirectory.appendingPathComponent(
          part.fileName,
          isDirectory: false
        )
      )
      try? fileManager.removeItem(
        at: stagingDirectory.appendingPathComponent(
          Self.resumeDataName(for: part.fileName),
          isDirectory: false
        )
      )
    }
  }

  private static func progressEvent(
    _ artifact: PinnedInstallerArtifact, phase: ArtifactStagingProgress.Phase, partIndex: Int?,
    bytesCompleted: UInt64
  ) -> ArtifactStagingProgress {
    ArtifactStagingProgress(
      role: artifact.role,
      fileName: artifact.fileName,
      phase: phase,
      partIndex: partIndex,
      partCount: artifact.parts.isEmpty ? nil : artifact.parts.count,
      bytesCompleted: bytesCompleted,
      totalBytes: artifact.expectedSizeBytes
    )
  }

  /// Bytes received by each part while several download at once. Totals are
  /// reported under the lock, so they never go backwards.
  private final class PartProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let sizes: [UInt64]
    private var received: [UInt64]

    init(sizes: [UInt64]) {
      self.sizes = sizes
      received = Array(repeating: 0, count: sizes.count)
    }

    func update(_ index: Int, _ bytes: UInt64, report: (UInt64) -> Void) {
      lock.withLock {
        received[index] = max(received[index], min(bytes, sizes[index]))
        report(received.reduce(0, +))
      }
    }
  }

  private func byteHandler(
    _ handler: ArtifactStagingProgressHandler?,
    artifact: PinnedInstallerArtifact,
    partIndex: Int?,
    partSizeBytes: UInt64,
    completedBytes: UInt64
  ) -> ArtifactByteProgressHandler? {
    guard let handler else {
      return nil
    }
    let role = artifact.role
    let fileName = artifact.fileName
    let partCount = artifact.parts.isEmpty ? nil : artifact.parts.count
    let totalBytes = artifact.expectedSizeBytes
    return { bytesReceived in
      handler(
        ArtifactStagingProgress(
          role: role,
          fileName: fileName,
          phase: .downloading,
          partIndex: partIndex,
          partCount: partCount,
          bytesCompleted: completedBytes + min(bytesReceived, partSizeBytes),
          totalBytes: totalBytes
        )
      )
    }
  }

  private func report(
    _ handler: ArtifactStagingProgressHandler?,
    artifact: PinnedInstallerArtifact,
    phase: ArtifactStagingProgress.Phase,
    partIndex: Int? = nil,
    bytesCompleted: UInt64
  ) {
    guard let handler else {
      return
    }
    handler(
      ArtifactStagingProgress(
        role: artifact.role,
        fileName: artifact.fileName,
        phase: phase,
        partIndex: partIndex,
        partCount: artifact.parts.isEmpty ? nil : artifact.parts.count,
        bytesCompleted: bytesCompleted,
        totalBytes: artifact.expectedSizeBytes
      )
    )
  }

  private func ensureSafeDirectory(
    _ directory: URL,
    fileManager: FileManager
  ) throws {
    var isDirectory: ObjCBool = false
    if fileManager.fileExists(
      atPath: directory.path,
      isDirectory: &isDirectory
    ) {
      let values = try directory.resourceValues(
        forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
      )
      guard isDirectory.boolValue,
        values.isDirectory == true,
        values.isSymbolicLink != true
      else {
        throw ArtifactStageError.unsafeStagingDirectory
      }
      return
    }

    try fileManager.createDirectory(
      at: directory,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    let values = try directory.resourceValues(
      forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
    )
    guard values.isDirectory == true, values.isSymbolicLink != true else {
      throw ArtifactStageError.unsafeStagingDirectory
    }
  }

  private func verify(
    _ artifact: PinnedInstallerArtifact,
    at fileURL: URL
  ) throws {
    try verify(
      fileName: artifact.fileName,
      expectedDigest: artifact.expectedDigest,
      expectedSizeBytes: artifact.expectedSizeBytes,
      at: fileURL
    )
  }

  private func verifyStreamed(
    fileName: String,
    expectedDigest: String,
    expectedSizeBytes: UInt64,
    streamedDigest: String,
    streamedSizeBytes: UInt64,
    at fileURL: URL
  ) throws {
    var info = stat()
    guard lstat(fileURL.path, &info) == 0,
      (info.st_mode & S_IFMT) == S_IFREG,
      info.st_uid == geteuid(),
      info.st_mode & 0o077 == 0,
      info.st_nlink == 1
    else {
      throw ArtifactStageError.unsafeStagedFile(fileName)
    }
    guard streamedSizeBytes == expectedSizeBytes else {
      throw ArtifactStageError.sizeMismatch(
        expected: expectedSizeBytes,
        actual: streamedSizeBytes
      )
    }
    guard UInt64(info.st_size) == expectedSizeBytes else {
      throw ArtifactStageError.sizeMismatch(
        expected: expectedSizeBytes,
        actual: UInt64(info.st_size)
      )
    }
    guard streamedDigest == expectedDigest else {
      throw ArtifactStageError.digestMismatch(
        expected: expectedDigest,
        actual: streamedDigest
      )
    }
  }

  private func verify(
    fileName: String,
    expectedDigest: String,
    expectedSizeBytes: UInt64,
    at fileURL: URL
  ) throws {
    let values = try fileURL.resourceValues(
      forKeys: [.isRegularFileKey, .isSymbolicLinkKey]
    )
    guard values.isRegularFile == true, values.isSymbolicLink != true else {
      throw ArtifactStageError.unsafeStagedFile(fileName)
    }

    let result = try digestAndSize(of: fileURL)
    guard result.size == expectedSizeBytes else {
      throw ArtifactStageError.sizeMismatch(
        expected: expectedSizeBytes,
        actual: result.size
      )
    }
    guard result.digest == expectedDigest else {
      throw ArtifactStageError.digestMismatch(
        expected: expectedDigest,
        actual: result.digest
      )
    }
  }

  private func digestAndSize(
    of fileURL: URL
  ) throws -> (digest: String, size: UInt64) {
    let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
    }
    defer { close(fd) }
    let scratch = UnsafeMutableRawPointer.allocate(byteCount: Self.chunkBytes, alignment: 4096)
    defer { scratch.deallocate() }
    var hasher = SHA256()
    var size: UInt64 = 0

    while true {
      let count = read(fd, scratch, Self.chunkBytes)
      if count < 0 && errno == EINTR { continue }
      guard count >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      if count == 0 { break }
      let addition = UInt64(count)
      guard !size.addingReportingOverflow(addition).overflow else {
        throw ArtifactStageError.invalidExpectedSize
      }
      size += addition
      hasher.update(bufferPointer: UnsafeRawBufferPointer(start: scratch, count: count))
    }

    let digest = SHA256Digest.prefixedHex(hasher.finalize())
    return (digest, size)
  }
}

enum ArtifactRenameResult: Equatable, Sendable {
  case success
  case failure(Int32)
}

struct AtomicArtifactFilePromoter: Sendable {
  private let renameOperation: @Sendable (URL, URL) -> ArtifactRenameResult

  init() {
    renameOperation = { source, destination in
      let result = source.path.withCString { sourcePath in
        destination.path.withCString { destinationPath in
          Darwin.rename(sourcePath, destinationPath)
        }
      }
      return result == 0 ? .success : .failure(Darwin.errno)
    }
  }

  init(
    renameOperation: @escaping @Sendable (URL, URL) -> ArtifactRenameResult
  ) {
    self.renameOperation = renameOperation
  }

  func promote(
    source: URL,
    pending: URL
  ) throws -> ArtifactMaterialization {
    switch renameOperation(source, pending) {
    case .success:
      return .atomicRename
    case .failure(EXDEV):
      try FileManager.default.copyItem(at: source, to: pending)
      return .verifiedCopyFallback
    case .failure(let code):
      throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
  }
}

public typealias ArtifactByteProgressHandler =
  @Sendable (
    _ bytesReceived: UInt64
  ) -> Void

struct DownloadedArtifact: Sendable {
  let fileURL: URL
  /// Digest computed while streaming the bytes into a private `0o600` file,
  /// when the downloader verified the stream itself.
  let streamedDigest: String?
  let streamedSizeBytes: UInt64?
}

protocol ArtifactDownloading: Sendable {
  func download(from sourceURL: URL) async throws -> URL
  func download(
    from sourceURL: URL,
    expectedSizeBytes: UInt64,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> URL
  /// Resumes from, and on interruption saves, what the transfer needs to
  /// continue at `resumeData`.
  func download(
    from sourceURL: URL,
    expectedSizeBytes: UInt64,
    resumeData: URL,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> URL
  /// Downloads and, when supported, hashes every byte as it streams to disk so
  /// staging can verify without a second read-back pass.
  func downloadVerifiedStream(
    from sourceURL: URL,
    expectedSizeBytes: UInt64,
    resumeData: URL,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> DownloadedArtifact
}

extension ArtifactDownloading {
  /// Downloaders that can't resume start again from the first byte.
  func download(
    from sourceURL: URL,
    expectedSizeBytes: UInt64,
    resumeData: URL,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> URL {
    try await download(from: sourceURL, expectedSizeBytes: expectedSizeBytes, onBytes: onBytes)
  }

  /// Bridges downloaders that only implement the unmetered form; the stager
  /// always calls the metered one.
  func download(
    from sourceURL: URL,
    expectedSizeBytes: UInt64,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> URL {
    try await download(from: sourceURL)
  }

  func downloadVerifiedStream(
    from sourceURL: URL,
    expectedSizeBytes: UInt64,
    resumeData: URL,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> DownloadedArtifact {
    let url = try await download(
      from: sourceURL,
      expectedSizeBytes: expectedSizeBytes,
      resumeData: resumeData,
      onBytes: onBytes
    )
    return DownloadedArtifact(fileURL: url, streamedDigest: nil, streamedSizeBytes: nil)
  }
}

/// Downloads one artifact per call over an ephemeral session, hashing bytes as
/// they stream into a private `0o600` file, reporting throttled byte counts,
/// supporting HTTP Range resume via `resumeData`, and cancelling any transfer
/// that exceeds the pinned size.
final class ProgressReportingArtifactDownloader: NSObject, ArtifactDownloading,
  URLSessionDataDelegate, @unchecked Sendable
{
  private final class SharedDownloadRouter: NSObject, URLSessionDataDelegate,
    @unchecked Sendable
  {
    private let lock = NSLock()
    private var owners = [ObjectIdentifier: ProgressReportingArtifactDownloader]()

    func register(_ owner: ProgressReportingArtifactDownloader, for key: ObjectIdentifier) {
      lock.withLock { owners[key] = owner }
    }

    func unregister(_ key: ObjectIdentifier) {
      lock.withLock { _ = owners.removeValue(forKey: key) }
    }

    private func owner(for key: ObjectIdentifier) -> ProgressReportingArtifactDownloader? {
      lock.withLock { owners[key] }
    }

    private func takeOwner(for key: ObjectIdentifier) -> ProgressReportingArtifactDownloader? {
      lock.withLock { owners.removeValue(forKey: key) }
    }

    func urlSession(
      _ session: URLSession,
      dataTask: URLSessionDataTask,
      didReceive response: URLResponse,
      completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
      guard let owner = owner(for: ObjectIdentifier(dataTask)) else {
        completionHandler(.cancel)
        return
      }
      owner.urlSession(
        session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
    }

    func urlSession(
      _ session: URLSession,
      dataTask: URLSessionDataTask,
      didReceive data: Data
    ) {
      owner(for: ObjectIdentifier(dataTask))?.urlSession(
        session, dataTask: dataTask, didReceive: data)
    }

    func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      didCompleteWithError error: (any Error)?
    ) {
      takeOwner(for: ObjectIdentifier(task))?.urlSession(
        session, task: task, didCompleteWithError: error)
    }
  }

  private static let reportIntervalSeconds: TimeInterval = 0.25
  private static let reportByteInterval: UInt64 = 16 * 1_048_576
  private static let writeBufferBytes = 1 << 20
  private static let partialMarkerAttribute = "org.aurorasilicon.installer.partial-v1"
  private static let sharedRouter = SharedDownloadRouter()
  private static let sharedSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.urlCache = nil
    config.httpMaximumConnectionsPerHost = 8
    config.timeoutIntervalForResource = 3600
    return URLSession(configuration: config, delegate: sharedRouter, delegateQueue: nil)
  }()
  private let configuration: URLSessionConfiguration?

  init(configuration: URLSessionConfiguration? = nil) {
    self.configuration = configuration
    super.init()
  }

  private final class StreamState: @unchecked Sendable {
    let continuation: CheckedContinuation<DownloadedArtifact, any Error>
    let expectedSizeBytes: UInt64
    let onBytes: ArtifactByteProgressHandler?
    let fileURL: URL
    let isResumePath: Bool
    var fd: Int32
    var hasher: SHA256
    var resumedOffset: UInt64
    var received: UInt64
    var writeBuffer: Data
    var responseAccepted = false
    var discardPartial = false
    var lastReportedBytes: UInt64 = 0
    var lastReportedAt: Date?
    var failure: (any Error)?
    var cancelledByCaller = false

    init(
      continuation: CheckedContinuation<DownloadedArtifact, any Error>,
      expectedSizeBytes: UInt64,
      onBytes: ArtifactByteProgressHandler?,
      fileURL: URL,
      isResumePath: Bool,
      fd: Int32,
      hasher: SHA256,
      resumedOffset: UInt64
    ) {
      self.continuation = continuation
      self.expectedSizeBytes = expectedSizeBytes
      self.onBytes = onBytes
      self.fileURL = fileURL
      self.isResumePath = isResumePath
      self.fd = fd
      self.hasher = hasher
      self.resumedOffset = resumedOffset
      self.received = resumedOffset
      self.writeBuffer = Data()
      self.writeBuffer.reserveCapacity(ProgressReportingArtifactDownloader.writeBufferBytes)
    }

    func closeFD() -> Int32 {
      guard fd >= 0 else { return 0 }
      let descriptor = fd
      fd = -1
      return close(descriptor)
    }

    deinit {
      if fd >= 0 { _ = close(fd) }
    }
  }

  private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
  }

  private let lock = NSLock()
  private var transfers = [ObjectIdentifier: StreamState]()

  func download(from sourceURL: URL) async throws -> URL {
    try await download(
      from: sourceURL,
      expectedSizeBytes: UInt64.max,
      onBytes: nil
    )
  }

  func download(
    from sourceURL: URL,
    expectedSizeBytes: UInt64,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> URL {
    try await transfer(
      sourceURL, expectedSizeBytes: expectedSizeBytes, resumeData: nil, onBytes: onBytes
    ).fileURL
  }

  func download(
    from sourceURL: URL,
    expectedSizeBytes: UInt64,
    resumeData: URL,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> URL {
    try await downloadVerifiedStream(
      from: sourceURL,
      expectedSizeBytes: expectedSizeBytes,
      resumeData: resumeData,
      onBytes: onBytes
    ).fileURL
  }

  /// An interrupted transfer leaves its private partial file at `resumeData`.
  /// The next call hashes the existing prefix and continues with HTTP `Range`,
  /// starting again from byte 0 if the server returns `200 OK` or rejects the
  /// range with `416`.
  func downloadVerifiedStream(
    from sourceURL: URL,
    expectedSizeBytes: UInt64,
    resumeData: URL,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> DownloadedArtifact {
    do {
      return try await transfer(
        sourceURL, expectedSizeBytes: expectedSizeBytes, resumeData: resumeData, onBytes: onBytes)
    } catch ArtifactStageError.unexpectedHTTPStatus(416)
      where !FileManager.default.fileExists(atPath: resumeData.path)
    {
      return try await transfer(
        sourceURL, expectedSizeBytes: expectedSizeBytes, resumeData: resumeData, onBytes: onBytes)
    }
  }

  private struct PreparedOutput {
    let fd: Int32
    let fileURL: URL
    let isResumePath: Bool
    let hasher: SHA256
    let resumedOffset: UInt64
    let validator: String?
  }

  private static func prepareOutput(
    resumeData: URL?, expectedSizeBytes: UInt64
  ) throws -> PreparedOutput {
    if let resumeData {
      if let resumed = try openExistingPartial(at: resumeData, expectedSizeBytes: expectedSizeBytes)
      {
        return resumed
      }
      _ = unlink(resumeData.path)
      let fd = open(resumeData.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      setPartialValidator("-", on: fd)
      return PreparedOutput(
        fd: fd, fileURL: resumeData, isResumePath: true, hasher: SHA256(), resumedOffset: 0,
        validator: nil)
    }
    let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(
      "aurora-artifact-download-\(UUID().uuidString.lowercased())",
      isDirectory: false
    )
    let fd = open(tempURL.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return PreparedOutput(
      fd: fd, fileURL: tempURL, isResumePath: false, hasher: SHA256(), resumedOffset: 0,
      validator: nil)
  }

  private static func openExistingPartial(
    at url: URL, expectedSizeBytes: UInt64
  ) throws -> PreparedOutput? {
    let fd = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return nil }
    var keepOpen = false
    defer { if !keepOpen { _ = close(fd) } }
    var info = stat()
    guard fstat(fd, &info) == 0,
      (info.st_mode & S_IFMT) == S_IFREG,
      info.st_uid == geteuid(),
      info.st_mode & 0o077 == 0,
      info.st_nlink == 1,
      info.st_size > 0,
      UInt64(info.st_size) < expectedSizeBytes,
      let marker = readPartialValidator(from: fd)
    else {
      return nil
    }
    let totalBytes = UInt64(info.st_size)
    let scratch = UnsafeMutableRawPointer.allocate(
      byteCount: VerifiedArtifactStager.chunkBytes, alignment: 4096)
    defer { scratch.deallocate() }
    var hasher = SHA256()
    var readTotal: UInt64 = 0
    while true {
      try Task.checkCancellation()
      let count = read(fd, scratch, VerifiedArtifactStager.chunkBytes)
      if count < 0 && errno == EINTR { continue }
      guard count >= 0 else { return nil }
      if count == 0 { break }
      readTotal += UInt64(count)
      hasher.update(bufferPointer: UnsafeRawBufferPointer(start: scratch, count: count))
    }
    guard readTotal == totalBytes, lseek(fd, off_t(totalBytes), SEEK_SET) == off_t(totalBytes)
    else {
      return nil
    }
    keepOpen = true
    return PreparedOutput(
      fd: fd, fileURL: url, isResumePath: true, hasher: hasher, resumedOffset: totalBytes,
      validator: marker == "-" ? nil : marker)
  }

  private static func setPartialValidator(_ value: String, on fd: Int32) {
    let bytes = Array(value.utf8)
    _ = bytes.withUnsafeBytes { buffer in
      fsetxattr(fd, partialMarkerAttribute, buffer.baseAddress, buffer.count, 0, 0)
    }
  }

  private static func readPartialValidator(from fd: Int32) -> String? {
    var buffer = [UInt8](repeating: 0, count: 512)
    let count = fgetxattr(fd, partialMarkerAttribute, &buffer, buffer.count, 0, 0)
    guard count > 0, count <= buffer.count else { return nil }
    return String(bytes: buffer.prefix(count), encoding: .utf8)
  }

  private static func extractValidator(from response: HTTPURLResponse) -> String? {
    if let etag = response.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(
      in: .whitespacesAndNewlines),
      etag.count >= 2,
      etag.hasPrefix("\""),
      etag.hasSuffix("\""),
      !etag.contains("\r"),
      !etag.contains("\n")
    {
      return etag
    }
    if let modified = response.value(forHTTPHeaderField: "Last-Modified")?.trimmingCharacters(
      in: .whitespacesAndNewlines),
      !modified.isEmpty,
      !modified.contains("\r"),
      !modified.contains("\n")
    {
      return modified
    }
    return nil
  }

  static func validPartialContentRange(
    _ header: String?, expectedStart: UInt64, expectedTotal: UInt64
  ) -> Bool {
    guard let header else { return false }
    let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.lowercased().hasPrefix("bytes ") else { return false }
    let rest = trimmed.dropFirst(6)
    let slashParts = rest.split(separator: "/", omittingEmptySubsequences: false)
    guard slashParts.count == 2 else { return false }
    let bounds = slashParts[0].split(separator: "-", omittingEmptySubsequences: false)
    guard bounds.count == 2,
      let start = UInt64(bounds[0]),
      let end = UInt64(bounds[1]),
      start == expectedStart,
      end >= start
    else { return false }
    let totalPart = slashParts[1]
    if totalPart == "*" {
      return expectedTotal == UInt64.max || end < expectedTotal
    }
    guard let total = UInt64(totalPart), end < total else { return false }
    return expectedTotal == UInt64.max || total == expectedTotal
  }

  private static func writeAll(_ bytes: Data, to fd: Int32) throws {
    guard !bytes.isEmpty else { return }
    try bytes.withUnsafeBytes { buffer in
      guard let base = buffer.baseAddress else { return }
      var written = 0
      while written < bytes.count {
        let count = write(fd, base.advanced(by: written), bytes.count - written)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        written += count
      }
    }
  }

  private func transfer(
    _ sourceURL: URL, expectedSizeBytes: UInt64, resumeData: URL?,
    onBytes: ArtifactByteProgressHandler?
  ) async throws -> DownloadedArtifact {
    try Task.checkCancellation()
    let output = try Self.prepareOutput(
      resumeData: resumeData, expectedSizeBytes: expectedSizeBytes)
    var handoffFD = output.fd
    defer {
      if handoffFD >= 0 {
        _ = close(handoffFD)
        if !output.isResumePath && output.resumedOffset == 0 {
          _ = unlink(output.fileURL.path)
        }
      }
    }

    let ephemeralSession: URLSession?
    let session: URLSession
    if let configuration {
      let custom = URLSession(
        configuration: configuration,
        delegate: self,
        delegateQueue: nil
      )
      ephemeralSession = custom
      session = custom
    } else {
      ephemeralSession = nil
      session = Self.sharedSession
    }
    defer { ephemeralSession?.finishTasksAndInvalidate() }

    var request = URLRequest(url: sourceURL)
    if output.resumedOffset > 0 {
      request.setValue("bytes=\(output.resumedOffset)-", forHTTPHeaderField: "Range")
      if let validator = output.validator {
        request.setValue(validator, forHTTPHeaderField: "If-Range")
      }
    }

    let task = session.dataTask(with: request)
    let key = ObjectIdentifier(task)
    if ephemeralSession == nil {
      Self.sharedRouter.register(self, for: key)
    }

    let cancelFlag = CancelFlag()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let state = StreamState(
          continuation: continuation,
          expectedSizeBytes: expectedSizeBytes,
          onBytes: onBytes,
          fileURL: output.fileURL,
          isResumePath: output.isResumePath,
          fd: output.fd,
          hasher: output.hasher,
          resumedOffset: output.resumedOffset
        )
        handoffFD = -1
        let alreadyCancelled = lock.withLock { () -> Bool in
          let cancelled = cancelFlag.isCancelled || Task.isCancelled
          if !cancelled {
            transfers[key] = state
          }
          return cancelled
        }
        if alreadyCancelled {
          if ephemeralSession == nil {
            Self.sharedRouter.unregister(key)
          }
          _ = state.closeFD()
          if !state.isResumePath || state.received == 0 {
            _ = unlink(state.fileURL.path)
          }
          task.cancel()
          continuation.resume(throwing: CancellationError())
        } else {
          task.resume()
        }
      }
    } onCancel: {
      cancelFlag.cancel()
      lock.withLock {
        transfers[key]?.cancelledByCaller = true
      }
      task.cancel()
    }
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let key = ObjectIdentifier(dataTask)
    guard let state = lock.withLock({ transfers[key] }) else {
      completionHandler(.cancel)
      return
    }
    guard let http = response as? HTTPURLResponse else {
      state.failure = URLError(.badServerResponse)
      state.discardPartial = true
      completionHandler(.cancel)
      return
    }
    if state.resumedOffset > 0 {
      switch http.statusCode {
      case 206:
        guard
          Self.validPartialContentRange(
            http.value(forHTTPHeaderField: "Content-Range"),
            expectedStart: state.resumedOffset,
            expectedTotal: state.expectedSizeBytes
          )
        else {
          state.failure = URLError(.badServerResponse)
          state.discardPartial = true
          completionHandler(.cancel)
          return
        }
        state.received = state.resumedOffset
        state.responseAccepted = true
        state.lastReportedBytes = state.received
        state.lastReportedAt = Date()
        state.onBytes?(state.received)
        completionHandler(.allow)
      case 200:
        if http.expectedContentLength > 0,
          UInt64(http.expectedContentLength) > state.expectedSizeBytes
        {
          state.failure = ArtifactStageError.sizeMismatch(
            expected: state.expectedSizeBytes,
            actual: UInt64(http.expectedContentLength)
          )
          state.discardPartial = true
          completionHandler(.cancel)
          return
        }
        guard ftruncate(state.fd, 0) == 0, lseek(state.fd, 0, SEEK_SET) == 0 else {
          state.failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
          state.discardPartial = true
          completionHandler(.cancel)
          return
        }
        state.hasher = SHA256()
        state.resumedOffset = 0
        state.received = 0
        state.writeBuffer.removeAll(keepingCapacity: true)
        if state.isResumePath {
          Self.setPartialValidator(Self.extractValidator(from: http) ?? "-", on: state.fd)
        }
        state.responseAccepted = true
        completionHandler(.allow)
      default:
        state.failure = ArtifactStageError.unexpectedHTTPStatus(http.statusCode)
        let transient =
          http.statusCode == 408 || http.statusCode == 429 || (500...599).contains(http.statusCode)
        state.discardPartial = !transient
        completionHandler(.cancel)
      }
      return
    }

    guard (200...299).contains(http.statusCode) else {
      state.failure = ArtifactStageError.unexpectedHTTPStatus(http.statusCode)
      state.discardPartial = true
      completionHandler(.cancel)
      return
    }
    if http.expectedContentLength > 0,
      UInt64(http.expectedContentLength) > state.expectedSizeBytes
    {
      state.failure = ArtifactStageError.sizeMismatch(
        expected: state.expectedSizeBytes,
        actual: UInt64(http.expectedContentLength)
      )
      state.discardPartial = true
      completionHandler(.cancel)
      return
    }
    if state.isResumePath {
      Self.setPartialValidator(Self.extractValidator(from: http) ?? "-", on: state.fd)
    }
    state.responseAccepted = true
    completionHandler(.allow)
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive data: Data
  ) {
    guard !data.isEmpty else { return }
    let key = ObjectIdentifier(dataTask)
    let state: StreamState? = lock.withLock {
      guard let current = transfers[key], !current.cancelledByCaller else { return nil }
      return current
    }
    guard let state, state.failure == nil else { return }

    let (newReceived, overflow) = state.received.addingReportingOverflow(UInt64(data.count))
    if overflow || newReceived > state.expectedSizeBytes {
      state.failure = ArtifactStageError.sizeMismatch(
        expected: state.expectedSizeBytes,
        actual: overflow ? UInt64.max : newReceived
      )
      state.discardPartial = true
      dataTask.cancel()
      return
    }

    state.hasher.update(data: data)
    state.received = newReceived
    state.writeBuffer.append(data)
    if state.writeBuffer.count >= Self.writeBufferBytes {
      do {
        try Self.writeAll(state.writeBuffer, to: state.fd)
        state.writeBuffer.removeAll(keepingCapacity: true)
      } catch {
        state.failure = error
        dataTask.cancel()
        return
      }
    }

    let now = Date()
    let elapsed =
      state.lastReportedAt.map { now.timeIntervalSince($0) }
      ?? Self.reportIntervalSeconds
    let delta =
      newReceived >= state.lastReportedBytes
      ? newReceived - state.lastReportedBytes : 0
    if elapsed >= Self.reportIntervalSeconds || delta >= Self.reportByteInterval {
      state.lastReportedAt = now
      state.lastReportedBytes = newReceived
      state.onBytes?(newReceived)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: (any Error)?
  ) {
    let key = ObjectIdentifier(task)
    guard let state = lock.withLock({ transfers.removeValue(forKey: key) }) else {
      return
    }

    if !state.discardPartial, !state.writeBuffer.isEmpty, state.fd >= 0 {
      do {
        try Self.writeAll(state.writeBuffer, to: state.fd)
        state.writeBuffer.removeAll(keepingCapacity: true)
      } catch {
        if state.failure == nil { state.failure = error }
      }
    }
    let closeStatus = state.closeFD()
    if closeStatus != 0, state.failure == nil, error == nil {
      state.failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    if let recordedFailure = state.failure {
      if state.discardPartial || !state.isResumePath || state.received == 0 {
        _ = unlink(state.fileURL.path)
      }
      state.continuation.resume(throwing: recordedFailure)
      return
    }

    let cancelled = state.cancelledByCaller || (error as? URLError)?.code == .cancelled
    if cancelled {
      if !state.isResumePath || state.received == 0 {
        _ = unlink(state.fileURL.path)
      }
      state.continuation.resume(throwing: CancellationError())
      return
    }

    if let error {
      if state.discardPartial || !state.isResumePath || state.received == 0 {
        _ = unlink(state.fileURL.path)
      }
      state.continuation.resume(throwing: error)
      return
    }

    guard state.responseAccepted else {
      _ = unlink(state.fileURL.path)
      state.continuation.resume(throwing: URLError(.badServerResponse))
      return
    }

    if state.expectedSizeBytes != UInt64.max, state.received != state.expectedSizeBytes {
      _ = unlink(state.fileURL.path)
      state.continuation.resume(
        throwing: ArtifactStageError.sizeMismatch(
          expected: state.expectedSizeBytes,
          actual: state.received
        ))
      return
    }

    var info = stat()
    guard lstat(state.fileURL.path, &info) == 0,
      (info.st_mode & S_IFMT) == S_IFREG,
      info.st_uid == geteuid(),
      info.st_mode & 0o077 == 0,
      info.st_nlink == 1,
      UInt64(info.st_size) == state.received
    else {
      _ = unlink(state.fileURL.path)
      state.continuation.resume(
        throwing: ArtifactStageError.unsafeStagedFile(state.fileURL.lastPathComponent))
      return
    }

    let digest = SHA256Digest.prefixedHex(state.hasher.finalize())
    if state.isResumePath {
      _ = removexattr(state.fileURL.path, Self.partialMarkerAttribute, XATTR_NOFOLLOW)
      let completedURL = state.fileURL.deletingLastPathComponent().appendingPathComponent(
        ".downloaded-\(UUID().uuidString.lowercased())",
        isDirectory: false
      )
      guard rename(state.fileURL.path, completedURL.path) == 0 else {
        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
        _ = unlink(state.fileURL.path)
        state.continuation.resume(throwing: POSIXError(code))
        return
      }
      state.continuation.resume(
        returning: DownloadedArtifact(
          fileURL: completedURL,
          streamedDigest: digest,
          streamedSizeBytes: state.received
        ))
    } else {
      state.continuation.resume(
        returning: DownloadedArtifact(
          fileURL: state.fileURL,
          streamedDigest: digest,
          streamedSizeBytes: state.received
        ))
    }
  }
}
