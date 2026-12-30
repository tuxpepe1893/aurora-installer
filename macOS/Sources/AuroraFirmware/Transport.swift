// SPDX-License-Identifier: MIT
import Foundation

func keyURL(_ raw: String) throws -> URL {
  let pattern =
    #"^https://(wkms-public\.apple\.com|fcs-keys-pub-prod\.cdn-apple\.com)/fcs-keys/[A-Za-z0-9_-]{43}=\z"#
  try require(
    raw.range(of: pattern, options: .regularExpression) != nil,
    "FCS URL is outside Apple's public service.")
  guard let url = URL(string: raw) else { throw RestoreFailure("Invalid FCS URL.") }
  return url
}
func appleRangeURL(_ raw: String) -> Bool {
  // A full macOS installer package from Apple's Software Update CDN is read
  // in ranges too (a custom stub's source); nothing else on that host.
  if AppleFullInstallerCatalog.packageURL(raw) != nil { return true }
  guard raw.hasPrefix("https://updates.cdn-apple.com/"), let u = URLComponents(string: raw) else {
    return false
  }
  return u.scheme == "https" && u.host == "updates.cdn-apple.com" && u.port == nil
    && u.user == nil && u.password == nil && u.query == nil && u.fragment == nil
}

final class RedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  let keyPath: String?
  private let lock = NSLock()
  private var redirects = 0
  init(keyPath: String?) { self.keyPath = keyPath }
  func allows(_ url: URL) -> Bool {
    lock.withLock {
      guard let keyPath, redirects < 2, url.path == keyPath,
        (try? keyURL(url.absoluteString)) != nil
      else { return false }
      redirects += 1
      return true
    }
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    guard let url = request.url, allows(url) else {
      completionHandler(nil)
      return
    }
    completionHandler(request)
  }
}

func httpBytes(
  _ request: URLRequest, maximum: Int, keyPath: String? = nil,
  validate: (HTTPURLResponse) throws -> Void
) async throws -> Data {
  var data = Data()
  data.reserveCapacity(maximum)
  try await httpStream(request, keyPath: keyPath, validate: validate) { chunk in
    try require(chunk.count <= maximum - data.count, "HTTP response exceeds its admitted length.")
    data.append(chunk)
  }
  return data
}

/// One long-lived session carries every request, so consecutive and
/// concurrent ranges reuse its connections instead of paying a TCP and TLS
/// handshake, and a fresh TCP slow start, for every range. Each request
/// brings its own redirect rules as its task delegate. A request still times
/// out after its own `timeoutInterval` without data; the whole transfer may
/// take longer, since ranges in flight together share the link.
let transportSession: URLSession = {
  let config = URLSessionConfiguration.ephemeral
  config.httpCookieStorage = nil
  config.urlCache = nil
  config.httpMaximumConnectionsPerHost = max(IPSWArchive.rangesInFlight, 12)
  config.timeoutIntervalForResource = 600
  return URLSession(configuration: config)
}()

#if os(macOS)
  private enum HTTPStreamEvent: @unchecked Sendable {
    case head(URLResponse)
    case chunk(Data)
  }

  /// Delivers response headers and raw `Data` chunks from `URLSessionDataTask`
  /// directly to `httpStream` without byte-by-byte `AsyncBytes` iteration,
  /// applying `RedirectPolicy` and bounding buffered body memory via task
  /// suspend/resume backpressure.
  private final class ChunkedStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let highWaterBytes = 2 << 20
    private static let lowWaterBytes = 1 << 20

    private let redirectPolicy: RedirectPolicy
    private let continuation: AsyncThrowingStream<HTTPStreamEvent, any Error>.Continuation
    private let lock = NSLock()
    private var bufferedBytes = 0
    private var suspendedTask: URLSessionDataTask?
    private var finished = false

    init(
      keyPath: String?,
      continuation: AsyncThrowingStream<HTTPStreamEvent, any Error>.Continuation
    ) {
      redirectPolicy = RedirectPolicy(keyPath: keyPath)
      self.continuation = continuation
    }

    func consumed(_ count: Int) {
      lock.withLock {
        bufferedBytes = max(0, bufferedBytes - count)
        if let task = suspendedTask, bufferedBytes <= Self.lowWaterBytes {
          suspendedTask = nil
          task.resume()
        }
      }
    }

    func finish() {
      let toCancel: URLSessionDataTask? = lock.withLock {
        finished = true
        let task = suspendedTask
        suspendedTask = nil
        return task
      }
      toCancel?.cancel()
      continuation.finish()
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      redirectPolicy.urlSession(
        session, task: task, willPerformHTTPRedirection: response, newRequest: request,
        completionHandler: completionHandler)
    }

    func urlSession(
      _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
      completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
      let active = lock.withLock { !finished }
      guard active else {
        completionHandler(.cancel)
        return
      }
      continuation.yield(.head(response))
      completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      guard !data.isEmpty else { return }
      let active: Bool = lock.withLock {
        guard !finished else { return false }
        bufferedBytes += data.count
        if bufferedBytes >= Self.highWaterBytes, suspendedTask == nil {
          suspendedTask = dataTask
          dataTask.suspend()
        }
        return true
      }
      if active {
        continuation.yield(.chunk(data))
      }
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
    ) {
      lock.withLock {
        finished = true
        suspendedTask = nil
      }
      if let error {
        continuation.finish(throwing: error)
      } else {
        continuation.finish()
      }
    }
  }
#endif

/// Validates the response head before handing on any body byte. The body
/// arrives in raw chunks; what arrived before a failure is handed on first,
/// so a resumed request continues after it.
func httpStream(
  _ request: URLRequest, keyPath: String? = nil,
  validate: (HTTPURLResponse) throws -> Void, receive: (Data) throws -> Void
) async throws {
  #if os(macOS)
    let (stream, continuation) = AsyncThrowingStream<HTTPStreamEvent, any Error>.makeStream()
    let delegate = ChunkedStreamDelegate(keyPath: keyPath, continuation: continuation)
    let task = transportSession.dataTask(with: request)
    task.delegate = delegate
    defer {
      task.cancel()
      delegate.finish()
    }
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      task.resume()
      var validated = false
      for try await event in stream {
        switch event {
        case .head(let response):
          guard let httpResponse = response as? HTTPURLResponse else {
            throw RestoreFailure("Invalid HTTP response.")
          }
          try validate(httpResponse)
          validated = true
        case .chunk(let chunk):
          delegate.consumed(chunk.count)
          try Task.checkCancellation()
          try receive(chunk)
        }
      }
      guard validated else { throw RestoreFailure("Invalid HTTP response.") }
    } onCancel: {
      task.cancel()
      continuation.finish(throwing: CancellationError())
    }
  #else
    let (bytes, response) = try await transportSession.bytes(
      for: request, delegate: RedirectPolicy(keyPath: keyPath))
    guard let response = response as? HTTPURLResponse else {
      throw RestoreFailure("Invalid HTTP response.")
    }
    try validate(response)
    let chunkBytes = 65_536
    var buffer = [UInt8]()
    buffer.reserveCapacity(chunkBytes)
    do {
      for try await byte in bytes {
        buffer.append(byte)
        if buffer.count == chunkBytes {
          try Task.checkCancellation()
          try receive(Data(buffer))
          buffer.removeAll(keepingCapacity: true)
        }
      }
    } catch {
      if !buffer.isEmpty, !(error is CancellationError) { try receive(Data(buffer)) }
      throw error
    }
    if !buffer.isEmpty { try receive(Data(buffer)) }
  #endif
}

/// Told about firmware transfers, for the installer's log. Display only: a
/// message names a host and file, never a key or credential.
public enum FirmwareTransferLog {
  public enum Level: Int, Sendable { case error, progress, debug }
  @TaskLocal public static var observer: (@Sendable (Level, String) -> Void)?

  static func note(_ level: Level, _ message: @autoclosure () -> String) {
    observer?(level, message())
  }

  static func name(_ url: URL) -> String {
    (url.host ?? "unknown host") + "/" + url.lastPathComponent
  }

  static func bytes(_ count: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
  }
}

/// A server error answer; a later attempt may succeed.
public struct HTTPServerError: Error, Equatable, Sendable {
  public let status: Int
}

/// Failures a later attempt can get past: the connection was lost or timed
/// out, there is no network yet, the host can't be reached right now, or the
/// server answered with an error. Anything else is final.
public enum TransientTransport {
  static let codes: [URLError.Code] = [
    .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
    .dnsLookupFailed, .notConnectedToInternet,
  ]
  /// Waits before attempts 2 through 6.
  static let delays: [Duration] = [
    .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16),
  ]

  public static func isTransient(_ error: any Error) -> Bool {
    if let error = error as? URLError { return codes.contains(error.code) }
    return error is HTTPServerError
  }
}

/// One HTTP exchange; fixtures replace the live session.
struct HTTPExchange: Sendable {
  var perform:
    @Sendable (URLRequest, (HTTPURLResponse) throws -> Void, (Data) throws -> Void) async throws
      -> Void
  var sleep: @Sendable (Duration) async throws -> Void

  static let live = HTTPExchange(
    perform: { request, validate, receive in
      try await httpStream(request, validate: validate, receive: receive)
    }, sleep: { try await Task.sleep(for: $0) })

  /// Retries transient failures with backoff. Cancellation and every other
  /// failure, and the last transient one, are thrown as they are. `label`
  /// names the transfer in the installer's log.
  func retrying(_ label: String = "", _ attempt: () async throws -> Void) async throws {
    var waited = 0
    while true {
      try Task.checkCancellation()
      do {
        return try await attempt()
      } catch {
        try Task.checkCancellation()
        guard TransientTransport.isTransient(error), waited < TransientTransport.delays.count
        else { throw error }
        FirmwareTransferLog.note(
          .progress,
          "\(label.isEmpty ? "Firmware transfer" : label) interrupted (\(error)); retrying in "
            + "\(TransientTransport.delays[waited]) (retry \(waited + 1) of "
            + "\(TransientTransport.delays.count))")
        try await sleep(TransientTransport.delays[waited])
        waited += 1
      }
    }
  }
}

func fetchKey(_ raw: String) async throws -> Data {
  let url = try keyURL(raw)
  var request = URLRequest(url: url)
  request.timeoutInterval = 30
  let key = try await httpBytes(request, maximum: 16384, keyPath: url.path) {
    try require($0.statusCode == 200, "Apple FCS service did not return a key.")
  }
  FirmwareTransferLog.note(.debug, "Fetched a firmware key from \(url.host ?? "Apple")")
  return key
}

/// One recipe range, retried like every other restore-image range: a lost
/// connection, a timeout or a server error waits out `TransientTransport`'s
/// backoff; any other failure (a wrong answer or a hash mismatch) gets two
/// quick further tries. The last failure is thrown as it is, so a transient
/// one still reads as a network problem.
func fetchRange(
  _ source: SourceRecord, record: RangeRecord, base: Int, exchange: HTTPExchange = .live
) async throws -> Data {
  let start = base + record.offset
  let end = start + record.size - 1
  var attempt = 0
  while true {
    try Task.checkCancellation()
    do {
      guard let url = URL(string: source.url) else { throw RestoreFailure("Invalid range URL.") }
      var request = URLRequest(url: url)
      request.timeoutInterval = 45
      request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      var data = Data()
      data.reserveCapacity(record.size)
      try await exchange.perform(
        request,
        { response in
          try IPSWHTTPRangeReader.serverError(response)
          let encoding = response.value(forHTTPHeaderField: "Content-Encoding") ?? ""
          try require(
            response.statusCode == 206
              && response.value(forHTTPHeaderField: "Content-Range")
                == "bytes \(start)-\(end)/\(source.sizeBytes)"
              && response.value(forHTTPHeaderField: "Content-Length") == String(record.size)
              && (encoding.isEmpty || encoding == "identity"),
            "Apple did not return the exact requested firmware range.")
        },
        { chunk in
          try require(
            chunk.count <= record.size - data.count, "HTTP response exceeds its admitted length.")
          data.append(chunk)
        })
      // A connection that closed early without an error is a lost connection.
      if data.count < record.size { throw URLError(.networkConnectionLost) }
      try require(
        data.count == record.size && data.sha256 == record.sha256,
        "Firmware range size or SHA-256 mismatch.")
      FirmwareTransferLog.note(
        .debug,
        "Fetched \(FirmwareTransferLog.bytes(record.size)) of "
          + "\(URL(string: source.url).map(FirmwareTransferLog.name) ?? "a firmware source"); "
          + "SHA-256 matches")
      return data
    } catch {
      try Task.checkCancellation()
      let transient = TransientTransport.isTransient(error)
      let retries = transient ? TransientTransport.delays.count : 2
      let retrying = attempt < retries
      FirmwareTransferLog.note(
        retrying ? .progress : .error,
        "Firmware range of \(URL(string: source.url).map(FirmwareTransferLog.name) ?? "a source") "
          + "failed (\(error))" + (retrying ? "; retrying" : ""))
      guard retrying else { throw error }
      try await exchange.sleep(
        transient ? TransientTransport.delays[attempt] : .milliseconds(250 * (attempt + 1)))
      attempt += 1
    }
  }
}

public func withDeadline<T: Sendable>(
  seconds: Int, operation: @escaping @Sendable () async throws -> T
) async throws -> T {
  try await withThrowingTaskGroup(of: T.self) { group in
    group.addTask(operation: operation)
    group.addTask {
      try await Task.sleep(for: .seconds(seconds))
      throw CancellationError()
    }
    defer { group.cancelAll() }
    return try await group.next()!
  }
}
