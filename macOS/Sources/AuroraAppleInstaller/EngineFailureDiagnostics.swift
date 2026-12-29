#if os(macOS)
  import Darwin
  import Foundation

  /// Why a native installation stage stopped, as the privileged helper
  /// classifies it. Anything it does not name is `unclassified`.
  ///
  /// The reason chooses wording and offers in the app. It never feeds a
  /// security decision: a re-plan it offers runs the full signed plan flow,
  /// and the disk-unchanged claim comes from the root-owned journal.
  public enum EngineFailureReason: Int, Equatable, Sendable, CaseIterable {
    case unclassified = 0
    /// The approved Linux allocation no longer fits what macOS can give up
    /// (`approved extent changed`, issue #105).
    case approvedSpaceChanged = 1
    /// The disk or partition layout changed after the plan was approved.
    case diskLayoutChanged = 2
    /// The engine refused this Mac model.
    case deviceUnsupported = 3
    /// The plan, request, or identity failed an integrity check.
    case planIntegrity = 4
    /// Native firmware preparation stopped before any disk change.
    case firmwarePreparation = 5
    case recoveryPreparation = 6
    /// This Mac's boot firmware or macOS is older than every OS firmware the
    /// release allows. The summary names the macOS version to update to.
    case macOSUpdateRequired = 7
    /// A download from Apple's servers failed after its transient retries.
    /// Older apps read this as unclassified.
    case networkUnavailable = 8
    /// The job was started by an older installer with an execution method
    /// this one no longer has. It cannot be continued; the person starts a
    /// new installation. Older apps show this as unclassified.
    case startOverRequired = 9
    /// macOS lacks the free space an installation step needs on it. The
    /// summary names the space needed and the space free, in gigabytes.
    /// Older apps show this as unclassified.
    case macOSSpaceRequired = 10
    /// The installation's boot loader is too old for this installer to reset
    /// it; updating the boot loader first makes it resettable. Older apps show
    /// this as unclassified.
    case reinstallRequired = 11
    /// A boot loader update stopped. The summary says why. Older apps show
    /// this as unclassified.
    case bootLoaderUpdateRefused = 12
    /// This Mac's own peripheral inputs (its calibration and radio data)
    /// could not be prepared, before any disk change. Downloads finished; the
    /// network and free space are not the cause. Older apps show this as
    /// unclassified.
    case peripheralInputs = 13
    /// macOS APFS verification failed before resizing the startup container
    /// (diskutil error -69716: Storage system verify or repair failed). Older
    /// apps show this as unclassified.
    case apfsVerificationFailed = 14
    /// macOS failed while resizing APFS container structures (diskutil error
    /// -69606: A problem occurred while resizing APFS Container structures).
    /// Older apps show this as unclassified.
    case apfsResizeFailed = 15
    /// The disk still holds partitions of an earlier installation of the
    /// same release, with the filesystem IDs this one would get. The summary
    /// names them. Older apps show this as unclassified.
    case earlierInstallationPresent = 16

    private static let macOSUpdatePrefix = "This Mac needs macOS "
    private static let macOSUpdateSuffix = " or later."

    /// The `.macOSUpdateRequired` summary, which carries the version across
    /// XPC. Nil for anything but a plain `26.6.2`-style version.
    public static func macOSUpdateSummary(version: String) -> String? {
      isPlainVersion(version) ? macOSUpdatePrefix + version + macOSUpdateSuffix : nil
    }

    /// The macOS version a `.macOSUpdateRequired` summary names, if it has
    /// exactly the shape `macOSUpdateSummary(version:)` produces.
    public static func requiredMacOSVersion(inSummary summary: String) -> String? {
      guard summary.hasPrefix(macOSUpdatePrefix), summary.hasSuffix(macOSUpdateSuffix),
        summary.count > macOSUpdatePrefix.count + macOSUpdateSuffix.count
      else { return nil }
      let version = String(
        summary.dropFirst(macOSUpdatePrefix.count).dropLast(macOSUpdateSuffix.count))
      return isPlainVersion(version) ? version : nil
    }

    /// One to three dot-separated runs of one to three ASCII digits.
    private static func isPlainVersion(_ version: String) -> Bool {
      let parts = version.split(separator: ".", omittingEmptySubsequences: false)
      return (1...3).contains(parts.count)
        && parts.allSatisfy { part in
          (1...3).contains(part.count)
            && part.unicodeScalars.allSatisfy { ("0"..."9").contains($0) }
        }
    }
  }

  /// The part of an engine failure that may leave the privileged helper: a
  /// typed reason, the exit status, whether the journal proves that nothing
  /// was changed, and one short redacted summary line for diagnostics.
  public struct EngineFailureNotice: Equatable, Sendable, CustomStringConvertible {
    public static let maximumSummaryCharacters = 200

    public let reason: EngineFailureReason
    public let exitStatus: Int32
    /// True only when the run's root-owned journal holds no event, checkpoint
    /// or completion record, i.e. no disk mutation began. Every engine
    /// mutation stage journals its start event before it touches the disk.
    public let diskUnchanged: Bool
    /// One redacted line, printable ASCII, for display and diagnostics only.
    public let summary: String

    public init(
      reason: EngineFailureReason,
      exitStatus: Int32,
      diskUnchanged: Bool,
      summary: String
    ) {
      self.reason = reason
      self.exitStatus = exitStatus
      self.diskUnchanged = diskUnchanged
      self.summary = Self.sanitizedSummary(summary)
    }

    public var description: String {
      "engineFailed(reason: \(reason), exit: \(exitStatus), diskUnchanged: \(diskUnchanged)"
        + (summary.isEmpty ? ")" : ", summary: \"\(summary)\")")
    }

    /// Printable ASCII only, one line, bounded. Applied on both sides of XPC
    /// so a malformed or hostile value can never carry control characters or
    /// unbounded text into the UI or logs.
    static func sanitizedSummary(
      _ value: String,
      limit: Int? = EngineFailureNotice.maximumSummaryCharacters
    ) -> String {
      var result = ""
      for scalar in value.unicodeScalars {
        if let limit, result.count >= limit { break }
        if scalar.value >= 0x20 && scalar.value < 0x7F {
          result.unicodeScalars.append(scalar)
        } else if scalar == "\t" {
          result.append(" ")
        } else if scalar == "\n" || scalar == "\r" {
          break
        }
      }
      return result.trimmingCharacters(in: .whitespaces)
    }
  }

  /// A failed engine run as the privileged helper sees it: the notice that may
  /// cross XPC plus the redacted stderr tail, which stays in the helper's
  /// root-only diagnostics directory.
  public struct EngineFailureReport: Equatable, Sendable {
    public let notice: EngineFailureNotice
    public let redactedStandardErrorTail: String

    public init(notice: EngineFailureNotice, redactedStandardErrorTail: String) {
      self.notice = notice
      self.redactedStandardErrorTail = redactedStandardErrorTail
    }
  }

  /// Turns a native stage's error description into something safe to keep in
  /// the helper's root-only diagnostics.
  ///
  /// Native stages hand the machine-owner password to macOS tools on their
  /// stdin and never put it in an error. This redactor is defense in depth for
  /// an unexpected tool or library message:
  /// - every occurrence of the exact password bytes is removed before the
  ///   bytes are decoded;
  /// - a tail that was truncated drops its first, partial line, so a password
  ///   split by the cut cannot survive as a fragment;
  /// - bytes literals and `key=value` / `key: value` pairs whose key names a
  ///   credential are replaced;
  /// - terminal escapes and control characters are removed.
  public enum EngineStandardErrorRedactor {
    public static let redaction = "[redacted]"
    /// The persisted tail after redaction.
    public static let maximumTailCharacters = 16_384

    public static func redact(
      _ captured: Data,
      truncated: Bool,
      secrets: [Data]
    ) -> String {
      let replacement = Data(redaction.utf8)
      var bytes = captured
      for secret in secrets where !secret.isEmpty {
        bytes = replacingOccurrences(of: secret, in: bytes, with: replacement)
      }
      var text = String(decoding: bytes, as: UTF8.self)
      if truncated, let newline = text.firstIndex(of: "\n") {
        text = String(text[text.index(after: newline)...])
      } else if truncated {
        text = ""
      }
      text = removingTerminalEscapes(text)
      // Escape removal can join a password that escapes had split, so the
      // exact-secret pass runs again on the cleaned text, for the secret as
      // given and as the same cleaning would leave it.
      for secret in secrets where !secret.isEmpty {
        let raw = String(decoding: secret, as: UTF8.self)
        for form in Set([raw, removingTerminalEscapes(raw)]) where !form.isEmpty {
          text = text.replacingOccurrences(of: form, with: redaction)
        }
      }
      text = text.replacingOccurrences(
        of: #"\bb(['"])(?:\\.|(?!\1).)*\1"#,
        with: "b'\(redaction)'",
        options: .regularExpression
      )
      // A credential-named key followed by `=` or `:` loses everything after
      // the separator to the end of the line, so multiword values
      // (`Authorization: Bearer x`) and escaped quotes cannot leave a tail.
      // Preserve bputil's "failed to set credential: <reason>" error prefix so
      // diagnostics keep the rejection reason; exact secrets are already
      // removed above and any later key=value on the line still matches.
      text = text.replacingOccurrences(
        of:
          #"(?im)\b(?!(?<=bputil: failed to set )credential:)([A-Za-z0-9_-]*(?:password|passwd|passphrase|secret|token|credential|api[_-]?key|authorization|bearer|cookie)[A-Za-z0-9_-]*)(\s*[=:]).*$"#,
        with: "$1$2 \(redaction)",
        options: .regularExpression
      )
      text = text.replacingOccurrences(
        // Schemes are case-insensitive (RFC 9110 11.1); over-redacting a
        // word that follows "basic" in ordinary text is the accepted cost.
        of: #"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]+"#,
        with: "$1 \(redaction)",
        options: .regularExpression
      )
      if text.count > maximumTailCharacters {
        text = String(text.suffix(maximumTailCharacters))
        if let newline = text.firstIndex(of: "\n") {
          text = String(text[text.index(after: newline)...])
        }
      }
      return text
    }

    static func removingTerminalEscapes(_ text: String) -> String {
      let withoutEscapes = text.replacingOccurrences(
        of: #"\x1B\[[0-9;?]*[ -/]*[@-~]"#,
        with: "",
        options: .regularExpression
      )
      var result = String.UnicodeScalarView()
      for scalar in withoutEscapes.unicodeScalars
      where scalar == "\n" || scalar == "\t"
        || (scalar.value >= 0x20 && scalar.value != 0x7F
          && !(0x80...0x9F).contains(scalar.value)
          && scalar.properties.generalCategory != .format)
      {
        result.append(scalar)
      }
      return String(result)
    }

    static func replacingOccurrences(
      of needle: Data,
      in haystack: Data,
      with replacement: Data
    ) -> Data {
      guard !needle.isEmpty, haystack.count >= needle.count else {
        return haystack
      }
      var output = Data()
      output.reserveCapacity(haystack.count)
      var index = haystack.startIndex
      while index < haystack.endIndex {
        if let range = haystack.range(of: needle, in: index..<haystack.endIndex) {
          output.append(haystack[index..<range.lowerBound])
          output.append(replacement)
          index = range.upperBound
        } else {
          output.append(haystack[index..<haystack.endIndex])
          break
        }
      }
      return output
    }
  }

  /// Keeps only the last `limit` bytes read from a pipe. A dispatch read
  /// source drains its own duplicate of the descriptor without blocking, so
  /// the engine can never stall on a full pipe. Each callback reads a bounded
  /// amount and stops once cancelled, and cancelling closes the descriptor,
  /// so a stray child holding stderr open, even one that keeps writing,
  /// cannot keep a thread or descriptor alive past `finish` or `cancel`.
  final class BoundedStandardErrorCollector: @unchecked Sendable {
    static let defaultLimit = 65_536
    static let maximumBytesPerCallback = 262_144
    static let maximumLineBufferBytes = 65_536

    enum SetupError: Error { case descriptorUnavailable }

    private let lock = NSLock()
    private let limit: Int
    private let onLine: (@Sendable (String) -> Void)?
    private var buffer = Data()
    private var lineBuffer = Data()
    private var truncated = false
    private var source: (any DispatchSourceRead)?
    private let drained = DispatchSemaphore(value: 0)
    private let queue = DispatchQueue(
      label: InstallerProductIdentity.appIdentifier + ".engine-stderr")

    init(
      limit: Int = BoundedStandardErrorCollector.defaultLimit,
      onLine: (@Sendable (String) -> Void)? = nil
    ) {
      self.limit = limit
      self.onLine = onLine
    }

    deinit {
      source?.cancel()
    }

    /// Call before launching the engine: a failure here must stop the launch
    /// rather than leave a running engine with nobody draining its stderr.
    func start(reading handle: FileHandle) throws {
      let descriptor = dup(handle.fileDescriptor)
      guard descriptor >= 0 else { throw SetupError.descriptorUnavailable }
      let flags = fcntl(descriptor, F_GETFL)
      guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
        flags >= 0,
        fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
      else {
        Darwin.close(descriptor)
        throw SetupError.descriptorUnavailable
      }
      let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
      source.setEventHandler { [weak self, weak source] in
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var consumed = 0
        while consumed < Self.maximumBytesPerCallback, source?.isCancelled == false {
          let count = chunk.withUnsafeMutableBytes {
            Darwin.read(descriptor, $0.baseAddress, $0.count)
          }
          if count > 0 {
            consumed += count
            self?.append(Data(chunk[0..<count]))
          } else if count < 0 && errno == EINTR {
            continue
          } else if count < 0 && errno == EAGAIN {
            return
          } else {
            self?.flushLine()
            source?.cancel()
            return
          }
        }
      }
      source.setCancelHandler { [drained] in
        Darwin.close(descriptor)
        drained.signal()
      }
      lock.withLock { self.source = source }
      source.resume()
    }

    /// Waits for EOF until the deadline, then cancels the reader, and returns
    /// the retained tail.
    func finish(timeout: DispatchTime = .now() + 5) -> (data: Data, truncated: Bool) {
      finish(timeout: timeout, flush: true)
    }

    /// Stops reading now; safe to call more than once.
    func cancel() {
      _ = finish(timeout: .now(), flush: false)
    }

    private func finish(timeout: DispatchTime, flush: Bool) -> (data: Data, truncated: Bool) {
      if let source = lock.withLock({ self.source }) {
        if drained.wait(timeout: timeout) == .timedOut {
          source.cancel()
          drained.wait()
        }
        lock.withLock { self.source = nil }
      }
      if flush { flushLine() }
      return lock.withLock { (buffer, truncated) }
    }

    func append(_ chunk: Data) {
      let lines: [String] = lock.withLock {
        buffer.append(chunk)
        if buffer.count > limit {
          buffer = Data(buffer.suffix(limit))
          truncated = true
        }
        guard onLine != nil else { return [] }
        lineBuffer.append(chunk)
        return drainCompleteLinesLocked()
      }
      if let onLine {
        for line in lines { onLine(line) }
      }
    }

    private func flushLine() {
      guard let onLine else { return }
      let trailing: String? = lock.withLock {
        guard !lineBuffer.isEmpty else { return nil }
        let raw = String(decoding: lineBuffer, as: UTF8.self)
        lineBuffer.removeAll(keepingCapacity: false)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
      }
      if let trailing { onLine(trailing) }
    }

    private func drainCompleteLinesLocked() -> [String] {
      var lines = [String]()
      var start = lineBuffer.startIndex
      while let delimiter = lineBuffer[start...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
        if delimiter > start {
          let trimmed = String(decoding: lineBuffer[start..<delimiter], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty { lines.append(trimmed) }
        }
        start = lineBuffer.index(after: delimiter)
      }
      if start > lineBuffer.startIndex {
        lineBuffer = Data(lineBuffer[start...])
      }
      if lineBuffer.count > Self.maximumLineBufferBytes {
        lineBuffer = Data(lineBuffer.suffix(Self.maximumLineBufferBytes))
      }
      return lines
    }
  }

  /// Root-only, credential-free diagnostics next to the helper's journals:
  /// `<helper working directory>/diagnostics/engine-failure-<time>.log`, and
  /// `installation-timing-<time>.log` after each attempt that reached its
  /// execution journal.
  public enum EngineFailureDiagnosticsStore {
    public static let directoryName = "diagnostics"
    static let maximumRetainedReports = 20
    static let failurePrefix = "engine-failure-"
    static let timingPrefix = "installation-timing-"

    @discardableResult
    public static func write(
      _ report: EngineFailureReport,
      operation: String,
      in workingDirectory: URL,
      now: Date = Date()
    ) -> URL? {
      let notice = report.notice
      return write(
        """
        Aurora installer engine failure
        time: \(timestamp(now))
        operation: \(operation)
        reason: \(notice.reason)
        exit status: \(notice.exitStatus)
        disk unchanged (journal has no mutation record): \(notice.diskUnchanged)
        summary: \(notice.summary)
        --- engine stderr (redacted tail) ---
        \(report.redactedStandardErrorTail)

        """, prefix: failurePrefix, in: workingDirectory, now: now)
    }

    /// Where an attempt spent its time, step by step.
    @discardableResult
    static func writeTiming(
      _ timing: InstallerTimingRecorder, outcome: String, in workingDirectory: URL,
      now: Date = Date()
    ) -> URL? {
      let summaryLine = timing.phaseSummaryLine().map { "summary: \($0)\n" } ?? ""
      return write(
        """
        Aurora installer timing
        time: \(timestamp(now))
        outcome: \(outcome)
        \(summaryLine)\(timing.summary)
        """, prefix: timingPrefix, in: workingDirectory, now: now)
    }

    private static func write(
      _ body: String, prefix: String, in workingDirectory: URL, now: Date
    ) -> URL? {
      let directory = workingDirectory.appendingPathComponent(
        directoryName, isDirectory: true)
      var status = stat()
      if lstat(directory.path, &status) != 0 {
        guard errno == ENOENT, mkdir(directory.path, S_IRWXU) == 0 else { return nil }
      }
      guard lstat(directory.path, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFDIR,
        status.st_uid == geteuid(),
        status.st_mode & 0o077 == 0
      else {
        return nil
      }
      let url = directory.appendingPathComponent(
        "\(prefix)\(timestamp(now)).log", isDirectory: false)
      let descriptor = Darwin.open(
        url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
      guard descriptor >= 0 else { return nil }
      let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      do {
        try handle.write(contentsOf: Data(body.utf8))
        try handle.synchronize()
      } catch {
        return nil
      }
      pruneOldReports(in: directory, prefix: prefix)
      return url
    }

    public static func timestamp(_ date: Date) -> String {
      let formatter = ISO8601DateFormatter()
      formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      formatter.timeZone = TimeZone(secondsFromGMT: 0)
      return formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
    }

    static func pruneOldReports(in directory: URL, prefix: String = failurePrefix) {
      guard
        let entries = try? FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: nil)
      else { return }
      let reports = entries.filter {
        $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "log"
      }.sorted { $0.lastPathComponent < $1.lastPathComponent }
      guard reports.count > maximumRetainedReports else { return }
      for stale in reports.prefix(reports.count - maximumRetainedReports) {
        try? FileManager.default.removeItem(at: stale)
      }
    }
  }

  /// The app's copy, in the person's own logs, of what the helper sent back:
  /// `~/Library/Logs/<app name>/engine-failure-<time>.log`.
  /// It holds only the XPC notice, which is already credential-free.
  public enum EngineFailureUserLog {
    public static let directoryName = InstallerProductIdentity.appName

    public static func defaultDirectory() -> URL? {
      FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
        .appendingPathComponent("Logs", isDirectory: true)
        .appendingPathComponent(directoryName, isDirectory: true)
    }

    @discardableResult
    public static func write(
      _ notice: EngineFailureNotice,
      operation: String,
      in directory: URL? = defaultDirectory(),
      now: Date = Date()
    ) -> URL? {
      guard let directory else { return nil }
      do {
        try FileManager.default.createDirectory(
          at: directory, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
      } catch {
        return nil
      }
      let stamp = EngineFailureDiagnosticsStore.timestamp(now)
      let url = directory.appendingPathComponent("engine-failure-\(stamp).log")
      let body = """
        Aurora installer engine failure
        time: \(stamp)
        operation: \(operation)
        reason: \(notice.reason)
        exit status: \(notice.exitStatus)
        disk unchanged (journal has no mutation record): \(notice.diskUnchanged)
        summary: \(notice.summary)
        The redacted engine output is kept by the installation service in
        \(InstallerProductIdentity.helperWorkingDirectory)/\(EngineFailureDiagnosticsStore.directoryName) (administrator access).

        """
      let descriptor = Darwin.open(
        url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
      guard descriptor >= 0 else { return nil }
      let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      guard (try? handle.write(contentsOf: Data(body.utf8))) != nil else { return nil }
      EngineFailureDiagnosticsStore.pruneOldReports(in: directory)
      return url
    }
  }
#endif
