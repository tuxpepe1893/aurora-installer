import Foundation

/// Sends one install report. It never affects the installation: every failure
/// is silent, and no cookie, credential, cache or redirect is used.
enum InstallStatsSender {
  static let endpoint = URL(string: "https://telemetry.aurorasilicon.org/api/report")!

  static func request(_ body: Data) -> URLRequest {
    var request = URLRequest(url: endpoint, timeoutInterval: 5)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    // The defaults name the system build and the person's languages.
    request.setValue("AuroraInstaller", forHTTPHeaderField: "User-Agent")
    request.setValue("en", forHTTPHeaderField: "Accept-Language")
    return request
  }

  /// Tries again only when the service didn't answer or was busy. The report's
  /// ID makes a repeat count once.
  static func shouldRetry(status: Int?) -> Bool {
    guard let status else { return true }
    return status >= 500
  }

  static func send(
    _ body: Data, retryDelay: Duration = .seconds(2),
    transport: @Sendable (URLRequest) async -> Int? = InstallStatsSender.post
  ) async -> Bool {
    for attempt in 0..<3 {
      if attempt > 0 { try? await Task.sleep(for: retryDelay) }
      let status = await transport(request(body))
      if status == 200 || status == 201 { return true }
      guard shouldRetry(status: status) else { return false }
    }
    return false
  }

  @Sendable private static func post(_ request: URLRequest) async -> Int? {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.timeoutIntervalForResource = 5
    let session = URLSession(
      configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let response = try? await session.data(for: request).1
    return (response as? HTTPURLResponse)?.statusCode
  }

  private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
      completionHandler(nil)
    }
  }
}
