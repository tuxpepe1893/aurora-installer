#if os(macOS)
  import Foundation
  import IOKit.pwr_mgt
  import Network

  public struct InstallerNetworkPathSnapshot: Equatable, Sendable {
    public let isSatisfied: Bool
    public let isExpensive: Bool
    public let isConstrained: Bool

    public init(isSatisfied: Bool, isExpensive: Bool, isConstrained: Bool) {
      self.isSatisfied = isSatisfied
      self.isExpensive = isExpensive
      self.isConstrained = isConstrained
    }

    /// Automatic background prefetch (such as Apple's recovery stub at launch)
    /// stays off on cellular/hotspot and Low Data Mode paths.
    public var allowsPrefetch: Bool {
      isSatisfied && !isExpensive && !isConstrained
    }

    /// True when macOS flags the path as expensive (Personal Hotspot over Wi-Fi
    /// or USB, cellular) or constrained (Low Data Mode).
    public var isMetered: Bool {
      isExpensive || isConstrained
    }

    /// Once the user chooses a system to install, download over any active
    /// internet connection (including Personal Hotspot, which macOS marks
    /// expensive even with Low Data Mode off) and warn about data usage instead
    /// of blocking.
    public var allowsPayloadDownload: Bool {
      isSatisfied
    }
  }

  public protocol InstallerNetworkPathObserving: Sendable {
    func current() -> InstallerNetworkPathSnapshot
    func updates() -> AsyncStream<InstallerNetworkPathSnapshot>
  }

  public protocol InstallerFreeSpaceChecking: Sendable {
    func availableBytes() throws -> UInt64
  }

  public protocol InstallerKeepAwakeHolding: Sendable {
    func acquire()
    func release()
  }

  public protocol PayloadPrefetchDownloading: Sendable {
    func download(
      report: @escaping @Sendable (_ completed: UInt64, _ total: UInt64) -> Void
    ) async throws
  }

  public enum PayloadPrefetchError: Error, Equatable, Sendable {
    case meteredNetwork
    case networkUnavailable
    case insufficientSpace(requiredBytes: UInt64, availableBytes: UInt64)
    case capacityUnavailable(path: String)
    case cancelled
    case failed(String)
  }

  /// Sorts prefetch errors into ones a later attempt can get past and says,
  /// in one sentence, what went wrong. The sentence is what the failed strip
  /// shows, so a report names the real check instead of a generic message.
  public enum PayloadPrefetchFailure {
    private static let transientURLErrors: Set<URLError.Code> = [
      .timedOut,
      .networkConnectionLost,
      .notConnectedToInternet,
      .cannotConnectToHost,
      .cannotFindHost,
      .dnsLookupFailed,
      .resourceUnavailable,
      .dataNotAllowed,
      .internationalRoamingOff,
      .callIsActive,
      .backgroundSessionWasDisconnected,
      .badServerResponse,
    ]

    /// Network faults and server-side hiccups. Size and digest mismatches,
    /// space, and staging conflicts are not retried.
    public static func isTransient(_ error: any Error) -> Bool {
      if let urlError = error as? URLError {
        return transientURLErrors.contains(urlError.code)
      }
      if case ArtifactStageError.unexpectedHTTPStatus(let status) = error {
        return status == 0 || status == 408 || status == 429 || (500...599).contains(status)
      }
      return false
    }

    public static func reason(
      for error: any Error,
      now: Date = Date(),
      timeZone: TimeZone = .current
    ) -> String {
      switch error {
      case PayloadPrefetchError.failed(let message):
        return message
      case PayloadPrefetchError.insufficientSpace(let required, let available):
        return "Not enough free space: the download needs \(bytes(required)) and "
          + "\(bytes(available)) is free."
      case PayloadPrefetchError.capacityUnavailable:
        return "The installer couldn't read the free space on the disk that holds its "
          + "staging folder."
      case PayloadPrefetchError.meteredNetwork:
        return "The download needs Wi-Fi or Ethernet without Low Data Mode."
      case PayloadPrefetchError.networkUnavailable:
        return "The download needs an internet connection."
      case PayloadPrefetchError.cancelled:
        return "The download was stopped."
      case ArtifactStageError.digestMismatch(let expected, let actual):
        return "The downloaded file does not match the signed release "
          + "(expected \(expected), got \(actual))."
      case ArtifactStageError.sizeMismatch(let expected, let actual):
        return "The downloaded file does not match the signed release "
          + "(expected \(expected) bytes, got \(actual))."
      case ArtifactStageError.unexpectedHTTPStatus(let status):
        return "The download server answered HTTP \(status)."
      case ArtifactStageError.destinationConflict(let name):
        return "A different copy of \(name) is already in the installer's staging folder."
      case ArtifactStageError.bundledArtifactMissing(let name):
        return "The offline installer is missing \(name). Download a complete copy."
      case let urlError as URLError:
        if SystemClockCheck.isCertificateDateError(urlError) {
          let formattedDate = SystemClockCheck.formattedLocalDate(now, timeZone: timeZone)
          return "The download couldn’t verify the server’s security certificate for this "
            + "Mac’s current date and time (\(formattedDate)). Check System Settings → General "
            + "→ Date & Time, then try again. If this date and time is correct, do not change "
            + "it — your network connection may not be secure."
        }
        return "The download was interrupted: \(urlError.localizedDescription)"
      default:
        return "The download failed: \(String(describing: error))"
      }
    }

    fileprivate static func bytes(_ value: UInt64) -> String {
      ByteCountFormatter.string(
        fromByteCount: Int64(clamping: value), countStyle: .file)
    }
  }

  public enum PayloadPrefetchState: Equatable, Sendable {
    case idle
    case waitingForNetwork
    case awaitingMeteredConfirmation(total: UInt64)
    case downloading(completed: UInt64, total: UInt64, metered: Bool)
    case paused(completed: UInt64, total: UInt64)
    case verifying
    case verified
    case failed(String)
    case cancelled
  }

  /// Downloads and verifies the selected channel while the disk-size screen is
  /// up. Offline paths pause until a connection returns; metered or hotspot
  /// paths wait for explicit confirmation before starting a new transfer so
  /// cellular data is not used automatically.
  public actor PayloadPrefetchController {
    private let network: any InstallerNetworkPathObserving
    private let requiresNetwork: Bool
    private let freeSpace: any InstallerFreeSpaceChecking
    private let keepAwake: any InstallerKeepAwakeHolding
    private let onState: @Sendable (PayloadPrefetchState) -> Void
    private var state: PayloadPrefetchState = .idle
    private var runTask: Task<Void, Error>?
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private var meteredApproved: Bool
    private var meteredWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private let retryDelays: [Duration]
    private let sleep: @Sendable (Duration) async throws -> Void
    private let retainedBytes: (@Sendable () -> UInt64)?
    private let savedPartBytes: @Sendable () -> UInt64

    /// A multi-gigabyte download on Wi-Fi meets dropped connections and stalls.
    /// Each is retried after these delays; the count starts again once a retry
    /// gets further than the one before.
    public static let defaultRetryDelays: [Duration] = [
      .seconds(2), .seconds(5), .seconds(15), .seconds(30), .seconds(60),
    ]

    public init(
      network: any InstallerNetworkPathObserving,
      freeSpace: any InstallerFreeSpaceChecking,
      keepAwake: any InstallerKeepAwakeHolding,
      retryDelays: [Duration] = PayloadPrefetchController.defaultRetryDelays,
      sleep: @escaping @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
      },
      retainedBytes: (@Sendable () -> UInt64)? = nil,
      savedPartBytes: @escaping @Sendable () -> UInt64 = { 0 },
      requiresNetwork: Bool = true,
      meteredApproved: Bool = false,
      onState: @escaping @Sendable (PayloadPrefetchState) -> Void = { _ in }
    ) {
      self.network = network
      self.requiresNetwork = requiresNetwork
      self.freeSpace = freeSpace
      self.keepAwake = keepAwake
      self.retryDelays = retryDelays
      self.sleep = sleep
      self.retainedBytes = retainedBytes
      self.savedPartBytes = savedPartBytes
      self.meteredApproved = meteredApproved
      self.onState = onState
    }

    public func currentState() -> PayloadPrefetchState {
      state
    }

    public func start(
      requiredBytes: UInt64,
      downloadBytes: UInt64? = nil,
      downloader: any PayloadPrefetchDownloading
    ) {
      start(requiredBytes: requiredBytes, downloadBytes: downloadBytes) {
        try await downloader.download { completed, total in
          Task { [weak self] in
            await self?.reportDownload(completed: completed, total: total)
          }
        }
        await self.reportVerifying()
      }
    }

    public func start(
      requiredBytes: UInt64,
      downloadBytes: UInt64? = nil,
      admitted: @Sendable () -> Bool = { true },
      work: @escaping @Sendable () async throws -> Void
    ) {
      guard admitted() else { return }
      runTask?.cancel()
      let expectedDownloadBytes = downloadBytes ?? requiredBytes
      runTask = Task {
        try await self.drive(
          requiredBytes: requiredBytes,
          downloadBytes: expectedDownloadBytes,
          work: work
        )
      }
    }

    public func reportDownload(completed: UInt64, total: UInt64) {
      guard case .downloading(_, _, let metered) = state else {
        return
      }
      setState(.downloading(completed: completed, total: total, metered: metered))
    }

    /// Only a running download moves to verifying; a late hop after the
    /// download finished, failed or was cancelled is ignored.
    public func reportVerifying() {
      guard case .downloading = state else {
        return
      }
      setState(.verifying)
    }

    public func approveMeteredDownload() {
      meteredApproved = true
      let pending = Array(meteredWaiters.values)
      meteredWaiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }

    public func cancel() {
      setState(.cancelled)
      runTask?.cancel()
      let pendingMetered = Array(meteredWaiters.values)
      meteredWaiters.removeAll()
      for waiter in pendingMetered {
        waiter.resume()
      }
      failWaiters(PayloadPrefetchError.cancelled)
    }

    public func cancelAndWait() async {
      let running = runTask
      cancel()
      _ = try? await running?.value
    }

    public func waitUntilVerified() async throws {
      switch state {
      case .verified:
        return
      case .failed(let message):
        throw PayloadPrefetchError.failed(message)
      case .cancelled:
        throw PayloadPrefetchError.cancelled
      default:
        break
      }
      try await withCheckedThrowingContinuation { continuation in
        waiters.append(continuation)
      }
    }

    private func drive(
      requiredBytes: UInt64,
      downloadBytes: UInt64,
      work: @escaping @Sendable () async throws -> Void
    ) async throws {
      var completed: UInt64 = 0
      var total: UInt64 = downloadBytes
      var transientFailures = 0
      var furthestFailure: UInt64 = 0
      while !Task.isCancelled {
        if case .cancelled = state {
          return
        }
        if case .paused(let current, let knownTotal) = state {
          completed = current
          total = knownTotal
        } else if case .downloading(let current, let knownTotal, _) = state {
          completed = current
          total = knownTotal
        }
        let path = network.current()
        if requiresNetwork && !path.allowsPayloadDownload {
          InstallerLog.progress("Download waiting for an internet connection", source: "download")
          if completed > 0 {
            setState(.paused(completed: completed, total: total))
          } else {
            setState(.waitingForNetwork)
          }
          await waitForNetwork()
          continue
        }
        do {
          let available = try freeSpace.availableBytes()
          var credited = retainedBytes.map { min(completed, $0()) } ?? completed
          // On relaunch, progress starts at zero even when whole parts remain.
          // Count them only for space, never as progress or metered approval.
          if requiredBytes > credited, available < requiredBytes - credited {
            credited = max(credited, min(downloadBytes, savedPartBytes()))
          }
          let requiredNow = requiredBytes > credited ? requiredBytes - credited : 0
          if available < requiredNow {
            let error = PayloadPrefetchError.insufficientSpace(
              requiredBytes: requiredNow,
              availableBytes: available
            )
            InstallerLog.error(PayloadPrefetchFailure.reason(for: error), source: "download")
            setState(.failed(PayloadPrefetchFailure.reason(for: error)))
            failWaiters(error)
            return
          }
        } catch {
          setState(.failed(PayloadPrefetchFailure.reason(for: error)))
          failWaiters(error)
          return
        }

        let metered = requiresNetwork && path.isMetered
        if metered && !meteredApproved && completed == 0 {
          let sizeNote = total > 0 ? " (\(PayloadPrefetchFailure.bytes(total)))" : ""
          InstallerLog.progress(
            "Waiting for confirmation to download over a hotspot or metered connection\(sizeNote)",
            source: "download")
          setState(.awaitingMeteredConfirmation(total: total))
          await waitForMeteredApprovalOrNetworkChange()
          continue
        }
        if metered {
          let sizeNote = total > 0 ? " (\(PayloadPrefetchFailure.bytes(total)))" : ""
          InstallerLog.progress(
            "Downloading over a hotspot or metered connection\(sizeNote)", source: "download")
        }
        setState(
          requiresNetwork
            ? .downloading(completed: completed, total: total, metered: metered) : .verifying)
        do {
          keepAwake.acquire()
          defer { keepAwake.release() }
          try await runInterruptible(work: work)
          try Task.checkCancellation()
          setState(.verified)
          resumeWaiters()
          return
        } catch is CancellationError {
          if case .cancelled = state {
            return
          }
          if case .downloading(let current, let knownTotal, _) = state {
            completed = current
            total = knownTotal
          }
          setState(.paused(completed: completed, total: total))
          await waitForNetwork()
        } catch PayloadPrefetchError.networkUnavailable {
          if case .downloading(let current, let knownTotal, _) = state {
            completed = current
            total = knownTotal
          }
          setState(.paused(completed: completed, total: total))
          await waitForNetwork()
        } catch PayloadPrefetchError.cancelled {
          setState(.cancelled)
          failWaiters(PayloadPrefetchError.cancelled)
          return
        } catch {
          if case .cancelled = state {
            return
          }
          if case .downloading(let current, let knownTotal, _) = state {
            completed = current
            total = knownTotal
          }
          if PayloadPrefetchFailure.isTransient(error) {
            if completed > furthestFailure {
              transientFailures = 0
              furthestFailure = completed
            }
            if transientFailures < retryDelays.count {
              let delay = retryDelays[transientFailures]
              transientFailures += 1
              InstallerLog.progress(
                "\(PayloadPrefetchFailure.reason(for: error)) Trying again in \(delay) "
                  + "(retry \(transientFailures) of \(retryDelays.count))", source: "download")
              setState(.paused(completed: completed, total: total))
              do {
                try await sleep(delay)
              } catch {
                break
              }
              continue
            }
          }
          InstallerLog.error(
            "Download stopped: \(PayloadPrefetchFailure.reason(for: error))", source: "download")
          setState(.failed(PayloadPrefetchFailure.reason(for: error)))
          failWaiters(error)
          return
        }
      }
      setState(.cancelled)
      failWaiters(PayloadPrefetchError.cancelled)
    }

    private func runInterruptible(
      work: @escaping @Sendable () async throws -> Void
    ) async throws {
      guard requiresNetwork else {
        try await work()
        return
      }
      let stream = network.updates()
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await work() }
        group.addTask {
          for await path in stream {
            if Task.isCancelled {
              return
            }
            if !path.allowsPayloadDownload {
              throw PayloadPrefetchError.networkUnavailable
            }
            await self.updateMetered(path.isMetered)
          }
        }
        do {
          try await group.next()
          group.cancelAll()
        } catch {
          group.cancelAll()
          throw error
        }
      }
    }

    private func updateMetered(_ metered: Bool) {
      guard case .downloading(let completed, let total, let currentMetered) = state,
        currentMetered != metered
      else {
        return
      }
      if metered {
        InstallerLog.progress(
          "Download continuing over a hotspot or metered connection", source: "download")
      }
      setState(.downloading(completed: completed, total: total, metered: metered))
    }

    private func waitForMeteredApprovalOrNetworkChange() async {
      let current = network.current()
      if meteredApproved || !current.allowsPayloadDownload || !current.isMetered {
        return
      }
      let stream = network.updates()
      await withTaskGroup(of: Void.self) { group in
        group.addTask {
          await self.waitForMeteredApproval()
        }
        group.addTask {
          for await path in stream {
            if Task.isCancelled {
              return
            }
            if !path.allowsPayloadDownload || !path.isMetered {
              return
            }
          }
        }
        await group.next()
        group.cancelAll()
      }
    }

    private func waitForMeteredApproval() async {
      if meteredApproved || Task.isCancelled {
        return
      }
      let id = UUID()
      await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          if meteredApproved || Task.isCancelled {
            continuation.resume()
            return
          }
          meteredWaiters[id] = continuation
        }
      } onCancel: {
        Task { await self.cancelMeteredWaiter(id) }
      }
    }

    private func cancelMeteredWaiter(_ id: UUID) {
      meteredWaiters.removeValue(forKey: id)?.resume()
    }

    private func waitForNetwork() async {
      if network.current().allowsPayloadDownload {
        return
      }
      for await path in network.updates() {
        if Task.isCancelled {
          return
        }
        if path.allowsPayloadDownload {
          return
        }
      }
    }

    private func setState(_ next: PayloadPrefetchState) {
      state = next
      onState(next)
    }

    private func resumeWaiters() {
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.resume()
      }
    }

    private func failWaiters(_ error: any Error) {
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.resume(throwing: error)
      }
    }
  }

  public final class NWInstallerNetworkPathObserver:
    InstallerNetworkPathObserving, @unchecked Sendable
  {
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var last = InstallerNetworkPathSnapshot(
      isSatisfied: false,
      isExpensive: true,
      isConstrained: true
    )
    private var continuations: [UUID: AsyncStream<InstallerNetworkPathSnapshot>.Continuation] = [:]

    public init() {
      monitor.pathUpdateHandler = { [weak self] path in
        self?.publish(
          InstallerNetworkPathSnapshot(
            isSatisfied: path.status == .satisfied,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
          )
        )
      }
      monitor.start(
        queue: DispatchQueue(label: InstallerProductIdentity.appIdentifier + ".prefetch.network"))
    }

    deinit {
      monitor.cancel()
    }

    public func current() -> InstallerNetworkPathSnapshot {
      lock.withLock { last }
    }

    public func updates() -> AsyncStream<InstallerNetworkPathSnapshot> {
      AsyncStream { continuation in
        let id = UUID()
        lock.lock()
        continuations[id] = continuation
        let snapshot = last
        lock.unlock()
        continuation.yield(snapshot)
        continuation.onTermination = { [weak self] _ in
          self?.lock.lock()
          self?.continuations[id] = nil
          self?.lock.unlock()
        }
      }
    }

    private func publish(_ snapshot: InstallerNetworkPathSnapshot) {
      lock.lock()
      last = snapshot
      let pending = Array(continuations.values)
      lock.unlock()
      for continuation in pending {
        continuation.yield(snapshot)
      }
    }
  }

  public struct StagingVolumeFreeSpace: InstallerFreeSpaceChecking, Sendable {
    private let directory: URL

    public init(directory: URL) {
      self.directory = directory
    }

    public func availableBytes() throws -> UInt64 {
      try Self.availableBytes(
        at: directory,
        importantCapacity: Self.importantUsageCapacity,
        filesystemCapacity: NativeStubRestoreCache.freeBytes)
    }

    /// Free bytes for the staging folder. A positive important-use reading
    /// is used as is. When that reading is missing, zero or negative, or
    /// the query throws, the free blocks of the same filesystem decide
    /// instead: macOS can return no important-use capacity until a restart
    /// on a volume that has plenty of room. A measured zero from the
    /// filesystem stays zero; a filesystem that cannot be read is an
    /// explicit error, never zero bytes.
    static func availableBytes(
      at directory: URL,
      importantCapacity: (URL) throws -> Int64?,
      filesystemCapacity: (URL) -> UInt64?
    ) throws -> UInt64 {
      let important: Int64?
      let importantReading: String
      do {
        important = try importantCapacity(directory)
        importantReading = important.map { "\($0) bytes" } ?? "none"
      } catch {
        important = nil
        importantReading = "unavailable (\(error))"
      }
      if let important, important > 0 { return UInt64(important) }
      guard let free = filesystemCapacity(directory) else {
        InstallerLog.error(
          "Staging free space at \(directory.path): important-use capacity "
            + "\(importantReading), filesystem free space unavailable",
          source: "download")
        throw PayloadPrefetchError.capacityUnavailable(path: directory.path)
      }
      InstallerLog.progress(
        "Staging free space at \(directory.path): important-use capacity "
          + "\(importantReading), using filesystem free space \(free) bytes",
        source: "download")
      return free
    }

    static func importantUsageCapacity(_ directory: URL) throws -> Int64? {
      try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        .volumeAvailableCapacityForImportantUsage
    }
  }

  public final class IOPMInstallerKeepAwake: InstallerKeepAwakeHolding, @unchecked Sendable {
    private let lock = NSLock()
    private var assertionID = IOPMAssertionID(0)
    private var held = false

    public init() {}

    public func acquire() {
      lock.lock()
      defer { lock.unlock() }
      guard !held else { return }
      var identifier = IOPMAssertionID(0)
      let created = IOPMAssertionCreateWithName(
        kIOPMAssertionTypeNoIdleSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        "Aurora installer downloading" as CFString,
        &identifier
      )
      guard created == kIOReturnSuccess else { return }
      assertionID = identifier
      held = true
    }

    public func release() {
      lock.lock()
      defer { lock.unlock() }
      guard held else { return }
      IOPMAssertionRelease(assertionID)
      held = false
      assertionID = IOPMAssertionID(0)
    }
  }

  /// A prefetch work directory one generation holds, by an exclusive lock on
  /// its `.lock` file, with the names a later attempt at the same payload can
  /// use: verified parts and the resume data of interrupted transfers.
  final class PrefetchWork: @unchecked Sendable {
    static let lockName = ".lock"
    let directory: URL
    private let keeping: Set<String>
    private let lock = NSLock()
    private var descriptor: Int32
    private var discard = false

    private init(directory: URL, keeping: Set<String>, descriptor: Int32) {
      self.directory = directory
      self.keeping = keeping
      self.descriptor = descriptor
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// Nil when another window's generation holds the directory.
    static func claim(_ directory: URL, keeping: Set<String>) -> PrefetchWork? {
      let descriptor = open(
        directory.appendingPathComponent(lockName).path,
        O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
      guard descriptor >= 0 else { return nil }
      guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
        close(descriptor)
        return nil
      }
      return PrefetchWork(directory: directory, keeping: keeping, descriptor: descriptor)
    }

    /// A failed digest or a conflicting file keeps nothing for the next attempt.
    func discardAll() {
      lock.withLock { discard = true }
    }

    /// Removes everything the next attempt can't use, then the directory once
    /// nothing is left, and gives up the lock.
    func release() {
      lock.withLock {
        guard descriptor >= 0 else { return }
        let fileManager = FileManager.default
        if discard {
          try? fileManager.removeItem(at: directory)
        } else {
          for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
          where name != Self.lockName && !keeping.contains(name) {
            try? fileManager.removeItem(at: directory.appendingPathComponent(name))
          }
          if (try? fileManager.contentsOfDirectory(atPath: directory.path))?
            .allSatisfy({ $0 == Self.lockName }) == true
          {
            try? fileManager.removeItem(at: directory)
          }
        }
        close(descriptor)
        descriptor = -1
      }
    }
  }

  /// One live prefetch at a time: reuse the in-flight controller when the
  /// artifact is unchanged, otherwise cancel it before starting the next.
  ///
  /// Each payload digest has one work directory. Its verified parts and the
  /// resume data of an interrupted part outlive a failed attempt, a
  /// cancellation and quitting, so Try again, a later preparation or the next
  /// launch continues instead of downloading again. A directory for another
  /// digest is removed when a generation starts, and another window that is
  /// already downloading the same payload keeps its directory: this one then
  /// works in a directory of its own.
  public final class PayloadPrefetchOrchestrator: @unchecked Sendable {
    public typealias StageHandler =
      @Sendable (
        PinnedInstallerArtifact, URL, ArtifactStagingProgressHandler?
      ) async throws -> StagedInstallerArtifact

    private let lock = NSLock()
    private let makeNetwork: @Sendable () -> any InstallerNetworkPathObserving
    private let makeKeepAwake: @Sendable () -> any InstallerKeepAwakeHolding
    private let makeFreeSpace: @Sendable (URL) -> any InstallerFreeSpaceChecking
    private let matchesPinned: @Sendable (PinnedInstallerArtifact, URL) -> Bool
    private let requiredFreeBytes: @Sendable (UInt64) -> UInt64
    private let requiresNetwork: @Sendable (PinnedInstallerArtifact) -> Bool
    private let stage: StageHandler

    private var generation = UUID()
    private var controller: PayloadPrefetchController?
    private var startupTask: Task<Void, Never>?
    private var retirementTask: Task<Void, Never>?
    private var runningDigest: String?
    private var meteredApproved = false
    private var latest: PayloadPrefetchState = .idle
    private var observers: [UUID: @Sendable (PayloadPrefetchState) -> Void] = [:]
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var cancelEpoch: UInt64 = 0
    /// Work directories this orchestrator holds for earlier generations.
    /// Another window's orchestrator shares the staging folder, so only
    /// these are ever reclaimed.
    private var ownedWorkDirectories: [PrefetchWork] = []

    public convenience init() {
      self.init(
        makeNetwork: { NWInstallerNetworkPathObserver() },
        makeKeepAwake: { IOPMInstallerKeepAwake() },
        makeFreeSpace: { StagingVolumeFreeSpace(directory: $0) },
        matchesPinned: { VerifiedArtifactStager().matches($0, at: $1) },
        requiredFreeBytes: { VerifiedArtifactStager.requiredFreeBytes(forPayloadSize: $0) },
        requiresNetwork: { VerifiedArtifactStager().requiresNetwork(for: $0) },
        stage: { artifact, directory, progress in
          try await InstallerAssetPreparer().stagePayload(
            artifact, in: directory, progress: progress)
        }
      )
    }

    public init(
      makeNetwork: @escaping @Sendable () -> any InstallerNetworkPathObserving,
      makeKeepAwake: @escaping @Sendable () -> any InstallerKeepAwakeHolding,
      makeFreeSpace: @escaping @Sendable (URL) -> any InstallerFreeSpaceChecking,
      matchesPinned: @escaping @Sendable (PinnedInstallerArtifact, URL) -> Bool,
      requiredFreeBytes: @escaping @Sendable (UInt64) -> UInt64,
      requiresNetwork: @escaping @Sendable (PinnedInstallerArtifact) -> Bool = { _ in true },
      stage: @escaping StageHandler
    ) {
      self.makeNetwork = makeNetwork
      self.makeKeepAwake = makeKeepAwake
      self.makeFreeSpace = makeFreeSpace
      self.matchesPinned = matchesPinned
      self.requiredFreeBytes = requiredFreeBytes
      self.requiresNetwork = requiresNetwork
      self.stage = stage
    }

    public func currentState() -> PayloadPrefetchState {
      lock.withLock { latest }
    }

    /// Reserves ownership under short locks; no hashing or file removal here.
    /// Callers sampling storage await waitForRetirement before their checks.
    public func begin(payload: StagedInstallerArtifact) {
      _ = reserveBegin(payload)
    }

    /// Confirms that the current generation may download over a hotspot or
    /// metered connection without waiting for unmetered Wi-Fi or Ethernet.
    public func approveMeteredDownload() {
      let activeController: PayloadPrefetchController? = lock.withLock {
        meteredApproved = true
        return controller
      }
      if let activeController {
        Task { await activeController.approveMeteredDownload() }
      }
    }

    private func reserveBegin(_ payload: StagedInstallerArtifact) -> Task<Void, Never>? {
      lock.lock()
      if runningDigest == payload.artifact.expectedDigest {
        switch latest {
        case .failed, .cancelled: break
        default:
          let retirement = retirementTask
          lock.unlock()
          return retirement
        }
      }
      let priorStartup = startupTask
      let priorRetirement = retirementTask
      let predecessor = controller
      let abandoned = ownedWorkDirectories
      controller = nil
      ownedWorkDirectories.removeAll()
      runningDigest = payload.artifact.expectedDigest
      meteredApproved = false
      generation = UUID()
      let generation = self.generation
      latest = .idle
      priorStartup?.cancel()
      let retirement = Self.retire(
        priorStartup: priorStartup, priorRetirement: priorRetirement,
        predecessor: predecessor, directories: abandoned)
      retirementTask = retirement
      // Install both handles before unlocking, so a successor cannot lose a
      // startup that has not yet registered its controller or work directory.
      startupTask = Task.detached(priority: .utility) { [self] in
        await retirement.value
        await startGeneration(payload, generation: generation)
      }
      lock.unlock()
      return retirement
    }

    private static func retire(
      priorStartup: Task<Void, Never>?, priorRetirement: Task<Void, Never>?,
      predecessor: PayloadPrefetchController?, directories: [PrefetchWork]
    ) -> Task<Void, Never> {
      Task.detached(priority: .utility) {
        await priorRetirement?.value
        // A controller may be registered but not started yet. Join startup
        // before cancelling its actual writer, then join that writer too.
        await priorStartup?.value
        await predecessor?.cancelAndWait()
        for directory in directories {
          directory.release()
        }
      }
    }

    static func workDirectoryName(for digest: String) -> String {
      "prefetch-" + (SHA256Digest(rawValue: digest)?.hexadecimal ?? digest)
    }

    static func retainedNames(for artifact: PinnedInstallerArtifact) -> Set<String> {
      let names = artifact.parts.map(\.fileName)
      return Set(names + (names + [artifact.fileName]).map(VerifiedArtifactStager.resumeDataName))
    }

    /// Work directories no live generation holds: other payloads', and those
    /// of earlier installers, which never kept anything.
    private static func removeAbandonedWork(in parent: URL, except current: URL) {
      for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
      where name.hasPrefix("prefetch-") && name != current.lastPathComponent {
        let directory = parent.appendingPathComponent(name, isDirectory: true)
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
          let abandoned = PrefetchWork.claim(directory, keeping: [])
        else { continue }
        abandoned.discardAll()
        abandoned.release()
      }
    }

    private static func waitSynchronously(_ retirement: Task<Void, Never>?) {
      guard let retirement else { return }
      let finished = DispatchSemaphore(value: 0)
      Task.detached {
        await retirement.value
        finished.signal()
      }
      finished.wait()
    }

    public func waitForRetirement() async throws {
      try Task.checkCancellation()
      let retirement = lock.withLock { retirementTask }
      await retirement?.value
      try Task.checkCancellation()
    }

    private func isCurrent(_ generation: UUID) -> Bool {
      lock.withLock { self.generation == generation }
    }

    private func requireCurrent(_ generation: UUID) throws {
      try Task.checkCancellation()
      guard isCurrent(generation) else { throw CancellationError() }
    }

    private func startGeneration(_ payload: StagedInstallerArtifact, generation: UUID) async {
      let artifact = payload.artifact
      let canonical = payload.fileURL
      let parent = canonical.deletingLastPathComponent()
      guard self.isCurrent(generation), !Task.isCancelled else { return }
      self.publish(.verifying, generation: generation)
      guard self.isCurrent(generation), !Task.isCancelled else { return }
      if self.matchesPinned(artifact, canonical) {
        self.publish(.verified, generation: generation)
        return
      }

      guard self.isCurrent(generation), !Task.isCancelled else { return }
      let claimed: PrefetchWork
      do {
        claimed = try Self.claimWork(for: artifact, in: parent, generation: generation)
      } catch {
        self.publish(
          .failed(PayloadPrefetchFailure.reason(for: error)), generation: generation)
        return
      }
      let work = claimed.directory
      Self.removeAbandonedWork(in: parent, except: work)
      let owned = self.lock.withLock { () -> Bool in
        guard self.generation == generation else { return false }
        self.ownedWorkDirectories.append(claimed)
        return true
      }
      guard owned else {
        claimed.release()
        return
      }

      let initialMeteredApproved = self.lock.withLock { self.meteredApproved }
      let controller = PayloadPrefetchController(
        network: self.makeNetwork(),
        freeSpace: self.makeFreeSpace(work),
        keepAwake: self.makeKeepAwake(),
        retainedBytes: { Self.regularFileBytes(in: work) },
        savedPartBytes: { Self.savedPartBytes(for: artifact, in: work) },
        requiresNetwork: self.requiresNetwork(artifact),
        meteredApproved: initialMeteredApproved,
        onState: { [weak self] state in
          self?.publish(state, generation: generation)
        }
      )
      let (current, approvedAfter) = self.lock.withLock { () -> (Bool, Bool) in
        guard self.generation == generation else { return (false, false) }
        self.controller = controller
        return (true, self.meteredApproved)
      }
      guard current else { return }
      if approvedAfter && !initialMeteredApproved {
        await controller.approveMeteredDownload()
      }

      let required = self.requiredFreeBytes(artifact.expectedSizeBytes)
      await controller.start(
        requiredBytes: required,
        downloadBytes: artifact.expectedSizeBytes,
        admitted: { self.isCurrent(generation) },
        work: {
          do {
            try self.requireCurrent(generation)
            let staged = try await self.stage(artifact, work) { event in
              Task {
                await controller.reportDownload(
                  completed: event.bytesCompleted,
                  total: event.totalBytes
                )
                if event.phase == .verified || event.phase == .assembling {
                  await controller.reportVerifying()
                }
              }
            }
            try self.promote(staged.fileURL, to: canonical, generation: generation)
            try? FileManager.default.removeItem(at: work)
          } catch {
            if Self.failsIntegrity(error) { claimed.discardAll() }
            throw error
          }
        })
    }

    /// The payload digest's own directory, or, while another window holds
    /// it, one for this generation alone that keeps nothing.
    private static func claimWork(
      for artifact: PinnedInstallerArtifact, in parent: URL, generation: UUID
    ) throws -> PrefetchWork {
      let shared = parent.appendingPathComponent(
        workDirectoryName(for: artifact.expectedDigest), isDirectory: true)
      try FileManager.default.createDirectory(
        at: shared, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      if let claimed = PrefetchWork.claim(shared, keeping: retainedNames(for: artifact)) {
        return claimed
      }
      let own = parent.appendingPathComponent(
        "prefetch-\(generation.uuidString.lowercased())", isDirectory: true)
      try FileManager.default.createDirectory(
        at: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      guard let claimed = PrefetchWork.claim(own, keeping: []) else {
        throw ArtifactStageError.unsafeStagingDirectory
      }
      return claimed
    }

    private static func failsIntegrity(_ error: any Error) -> Bool {
      switch error as? ArtifactStageError {
      case .digestMismatch, .sizeMismatch, .destinationConflict, .unsafeStagedFile,
        .unsafeStagingDirectory:
        true
      default:
        false
      }
    }

    /// Payload bytes already on the staging volume: the promoted file, or
    /// what this orchestrator's downloads hold so far.
    public func bytesOnDisk(for payload: StagedInstallerArtifact) -> UInt64 {
      let size = payload.artifact.expectedSizeBytes
      if let attributes = try? FileManager.default.attributesOfItem(
        atPath: payload.fileURL.path),
        attributes[.type] as? FileAttributeType == .typeRegular,
        (attributes[.size] as? NSNumber)?.uint64Value == size
      {
        return size
      }
      let owned = lock.withLock { ownedWorkDirectories }
      var total: UInt64 = 0
      for work in owned {
        total &+= Self.regularFileBytes(in: work.directory)
      }
      return min(size, total)
    }

    public func waitUntilVerified(
      progress: @escaping @Sendable (PayloadPrefetchState) -> Void
    ) async throws {
      let token = UUID()
      let (current, epoch) = lock.withLock { () -> (PayloadPrefetchState, UInt64) in
        observers[token] = progress
        return (latest, cancelEpoch)
      }
      defer { lock.withLock { observers[token] = nil } }
      progress(current)
      switch current {
      case .verified:
        return
      case .failed(let message):
        throw PayloadPrefetchError.failed(message)
      case .cancelled:
        throw PayloadPrefetchError.cancelled
      default:
        break
      }
      // A watcher that stops watching leaves the shared download running.
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, any Error>) in
          lock.lock()
          if Task.isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
          }
          if cancelEpoch != epoch {
            lock.unlock()
            continuation.resume(throwing: PayloadPrefetchError.cancelled)
            return
          }
          switch latest {
          case .verified:
            lock.unlock()
            continuation.resume()
          case .failed(let message):
            lock.unlock()
            continuation.resume(throwing: PayloadPrefetchError.failed(message))
          case .cancelled:
            lock.unlock()
            continuation.resume(throwing: PayloadPrefetchError.cancelled)
          default:
            waiters[token] = continuation
            lock.unlock()
          }
        }
      } onCancel: {
        let waiter = lock.withLock { waiters.removeValue(forKey: token) }
        waiter?.resume(throwing: CancellationError())
      }
    }

    /// Explicit quit cleanup joins retirement before the process can exit.
    /// Invoked outside the startup/writer and their progress callbacks.
    public func cancelAndDrainForQuit() {
      Self.waitSynchronously(reserveCancellation())
    }

    /// Pauses the app-side prefetch and waits for active writers to retire so
    /// the privileged helper can safely clone verified parts from the work
    /// directory and finish the download in parallel with disk preparation.
    /// Returns `nil` when the canonical payload file is already complete.
    public func pauseForHelperHandoff(for payload: StagedInstallerArtifact) async -> URL? {
      let alreadyVerified = lock.withLock {
        runningDigest == payload.artifact.expectedDigest && latest == .verified
      }
      if alreadyVerified, FileManager.default.fileExists(atPath: payload.fileURL.path) {
        return nil
      }
      let retirement = reserveCancellation()
      await retirement.value
      if FileManager.default.fileExists(atPath: payload.fileURL.path),
        matchesPinned(payload.artifact, payload.fileURL)
      {
        return nil
      }
      return payload.fileURL.deletingLastPathComponent().appendingPathComponent(
        Self.workDirectoryName(for: payload.artifact.expectedDigest),
        isDirectory: true
      )
    }

    /// Logical cancellation returns immediately; owned retirement runs off-main.
    public func cancel() {
      _ = reserveCancellation()
    }

    private func reserveCancellation() -> Task<Void, Never> {
      lock.lock()
      latest = .idle
      runningDigest = nil
      meteredApproved = false
      cancelEpoch &+= 1
      let predecessor = controller
      let priorStartup = startupTask
      let priorRetirement = retirementTask
      let abandoned = ownedWorkDirectories
      controller = nil
      startupTask = nil
      ownedWorkDirectories.removeAll()
      generation = UUID()
      let cancelledGeneration = generation
      let pending = Array(waiters.values)
      waiters.removeAll()
      let observers = Array(self.observers.values)
      priorStartup?.cancel()
      let retirement = Self.retire(
        priorStartup: priorStartup, priorRetirement: priorRetirement,
        predecessor: predecessor, directories: abandoned)
      retirementTask = retirement
      lock.unlock()
      for waiter in pending { waiter.resume(throwing: PayloadPrefetchError.cancelled) }
      for observer in observers {
        if isCurrent(cancelledGeneration) { observer(.idle) }
      }
      return retirement
    }

    /// Checks and publishes under one lock hold, so a replaced or cancelled
    /// download can never write its result into the current one.
    private func publish(_ state: PayloadPrefetchState, generation: UUID) {
      let observers: [@Sendable (PayloadPrefetchState) -> Void]
      let pending: [CheckedContinuation<Void, any Error>]
      lock.lock()
      guard self.generation == generation else {
        lock.unlock()
        return
      }
      latest = state
      observers = Array(self.observers.values)
      switch state {
      case .verified:
        pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
          waiter.resume()
        }
      case .failed(let message):
        pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
          waiter.resume(throwing: PayloadPrefetchError.failed(message))
        }
      case .cancelled:
        pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for waiter in pending {
          waiter.resume(throwing: PayloadPrefetchError.cancelled)
        }
      default:
        pending = []
        lock.unlock()
      }
      _ = pending
      for observer in observers {
        observer(state)
      }
    }

    /// Only count exact-size regular files named in this payload. The stager
    /// checks their digests before it downloads or assembles anything.
    static func savedPartBytes(for artifact: PinnedInstallerArtifact, in directory: URL) -> UInt64 {
      artifact.parts.reduce(0) { total, part in
        var info = stat()
        guard lstat(directory.appendingPathComponent(part.fileName).path, &info) == 0,
          info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
          UInt64(info.st_size) == part.expectedSizeBytes
        else { return total }
        return total + part.expectedSizeBytes
      }
    }

    static func regularFileBytes(in directory: URL) -> UInt64 {
      guard
        let entries = try? FileManager.default.contentsOfDirectory(
          at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
      else { return 0 }
      var total: UInt64 = 0
      for entry in entries {
        guard let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
          values.isRegularFile == true, let size = values.fileSize, size > 0
        else { continue }
        total &+= UInt64(size)
      }
      return total
    }

    private func promote(_ staged: URL, to canonical: URL, generation: UUID) throws {
      try Task.checkCancellation()
      try lock.withLock {
        guard self.generation == generation, !Task.isCancelled else { throw CancellationError() }
        try promoteCurrent(staged, to: canonical)
      }
    }

    private func promoteCurrent(_ staged: URL, to canonical: URL) throws {
      let fileManager = FileManager.default
      guard staged != canonical else { return }
      if fileManager.fileExists(atPath: canonical.path) {
        _ = try fileManager.replaceItemAt(canonical, withItemAt: staged)
      } else {
        try fileManager.moveItem(at: staged, to: canonical)
      }
    }
  }
#endif
