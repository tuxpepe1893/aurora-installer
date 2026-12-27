import Foundation

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

private func freshOpenReadOnly(_ path: String) -> Int32 {
  open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
}

/// A restore image read through bounded ranges, from a local file or Apple's
/// update CDN. Every remote response must be a 206 for exactly the bytes
/// asked for, of the same image size and ETag as the first answer.
struct FreshRestoreImageSource {
  /// Closes the image when the last reader of it goes away.
  private final class Descriptor {
    let descriptor: Int32
    init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { close(descriptor) }
  }

  struct Failure: Error, LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
  }

  let source: String
  let size: Int
  let read: RestoreImageMember.Read

  private static func refuse(_ message: String) -> Failure { Failure(message: message) }

  /// A local file, or an https://updates.cdn-apple.com/ restore image.
  static func open(_ source: String) throws -> Self {
    guard source.contains("://"), !source.hasPrefix("/"), !source.hasPrefix(".") else {
      let url = URL(fileURLWithPath: source)
      var info = stat()
      guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
        throw refuse("can't read \(source): not a regular file")
      }
      // Read with pread into each caller's own buffer: FileHandle reads
      // autorelease theirs, which a multi-gigabyte restore image would pile
      // up in recoveryOS, where there is no swap.
      let descriptor = freshOpenReadOnly(url.path)
      guard descriptor >= 0 else {
        throw refuse("can't read \(source): \(String(cString: strerror(errno)))")
      }
      let file = Descriptor(descriptor)
      var opened = stat()
      guard fstat(descriptor, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
        opened.st_dev == info.st_dev, opened.st_ino == info.st_ino, opened.st_size >= 0
      else { throw refuse("can't read \(source): not a regular file") }
      let size = Int(opened.st_size)
      return Self(
        source: source, size: size,
        read: { offset, count in
          guard offset >= 0, count >= 0, offset <= size - count else {
            throw RestoreImageMember.Failure.invalidArchive
          }
          if count == 0 { return Data() }
          var data = Data(count: count)
          try data.withUnsafeMutableBytes { raw in
            var done = 0
            while done < count {
              let got = pread(
                file.descriptor, raw.baseAddress!.advanced(by: done), count - done,
                off_t(offset + done))
              if got < 0, errno == EINTR { continue }
              guard got > 0 else { throw RestoreImageMember.Failure.shortRead }
              done += got
            }
          }
          return data
        })
    }
    guard let url = URLComponents(string: source), url.scheme == "https",
      url.host == "updates.cdn-apple.com", url.port == nil, url.user == nil,
      url.password == nil, url.query == nil, url.fragment == nil, let location = url.url
    else {
      throw refuse("\(source) is not a restore image on https://updates.cdn-apple.com/")
    }
    let (_, first) = try fetch(location, 0, 1, expected: nil)
    guard let first else {
      throw refuse("\(source) didn't report its size and a strong ETag")
    }
    return Self(
      source: source, size: first.size,
      read: { offset, count in try fetch(location, offset, count, expected: first).0 })
  }

  /// One range request: no redirect is followed (a redirect could leave
  /// Apple's CDN). Check the range and version before accepting the body.
  final class RangeTask: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let offset: Int
    let limit: Int
    let expected: RestoreImageVersion?
    var version: RestoreImageVersion?
    var data = Data()
    var response: HTTPURLResponse?
    var error: Error?
    let done = DispatchSemaphore(value: 0)
    init(offset: Int, limit: Int, expected: RestoreImageVersion?) {
      self.offset = offset
      self.limit = limit
      self.expected = expected
    }
    func urlSession(
      _ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping (URLRequest?) -> Void
    ) {
      self.response = response
      completionHandler(nil)
    }
    func urlSession(
      _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
      completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
      self.response = response as? HTTPURLResponse
      if let http = self.response {
        version = RestoreImageVersion(
          status: http.statusCode, range: http.value(forHTTPHeaderField: "Content-Range"),
          tag: http.value(forHTTPHeaderField: "ETag"), offset: offset, last: offset + limit - 1,
          expected: expected)
      }
      completionHandler(version == nil ? .cancel : .allow)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      guard data.count <= limit - self.data.count else {
        version = nil
        dataTask.cancel()
        return
      }
      self.data.append(data)
    }
    func urlSession(
      _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
    ) {
      self.error = error
      done.signal()
    }
  }

  static func fetch(
    _ url: URL, _ offset: Int, _ count: Int, expected: RestoreImageVersion?
  ) throws -> (Data, RestoreImageVersion?) {
    if count == 0 { return (Data(), expected) }
    guard offset >= 0, count > 0, offset <= Int.max - count else {
      throw refuse("invalid range \(offset)+\(count) for \(url.absoluteString)")
    }
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
    let last = offset + count - 1
    request.setValue("bytes=\(offset)-\(last)", forHTTPHeaderField: "Range")
    if let expected { request.setValue(expected.tag, forHTTPHeaderField: "If-Match") }
    let task = RangeTask(offset: offset, limit: count, expected: expected)
    let session = URLSession(configuration: .ephemeral, delegate: task, delegateQueue: nil)
    session.dataTask(with: request).resume()
    task.done.wait()
    session.finishTasksAndInvalidate()
    let what = "\(url.absoluteString) didn't return bytes \(offset)-\(last)"
    guard let response = task.response else {
      throw refuse(
        "can't read \(url.absoluteString): \(task.error?.localizedDescription ?? "no response")"
      )
    }
    guard response.statusCode == 206 else {
      throw refuse("\(what) (HTTP \(response.statusCode))")
    }
    guard let version = task.version else {
      throw refuse("\(what) (invalid range, size or ETag)")
    }
    if let error = task.error {
      throw refuse("can't read \(url.absoluteString): \(error.localizedDescription)")
    }
    guard task.data.count == count else { throw refuse(what) }
    return (task.data, version)
  }

  /// Whether `url` is a plain HTTPS URL on one of Apple's public FCS key hosts.
  static func releaseKeyURLAdmitted(_ url: URL?) -> Bool {
    guard let url else { return false }
    return url.scheme == "https" && url.port == nil && url.user == nil && url.password == nil
      && url.query == nil && url.fragment == nil
      && ["wkms-public.apple.com", "fcs-keys-pub-prod.cdn-apple.com"].contains(url.host ?? "")
  }

  /// Whether the `count`th redirect of a release key fetch is followed: only
  /// the first, and only to an admitted URL.
  static func releaseKeyRedirectAdmitted(_ count: Int, to url: URL?) -> Bool {
    count == 1 && releaseKeyURLAdmitted(url)
  }

  /// Fetches a release key PEM from the key URL an archive names. Only
  /// Apple's public FCS key hosts are admitted. Apple's key service answers
  /// with a redirect to its CDN, so one redirect to an admitted URL is
  /// followed and any other is refused; the response is bounded, and the
  /// body must be the whole 200 response.
  static func fetchReleaseKey(_ url: URL, maximum: Int = 16384) throws -> Data {
    guard releaseKeyURLAdmitted(url)
    else { throw refuse("the release key URL isn't on Apple's public FCS service") }
    final class Task: NSObject, URLSessionDataDelegate, @unchecked Sendable {
      let maximum: Int
      var response: HTTPURLResponse?
      var data = Data()
      var error: Error?
      var tooLarge = false
      var redirects = 0
      var refusedRedirect = false
      let done = DispatchSemaphore(value: 0)
      init(maximum: Int) { self.maximum = maximum }
      func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
      ) {
        redirects += 1
        guard FreshRestoreImageSource.releaseKeyRedirectAdmitted(redirects, to: request.url) else {
          refusedRedirect = true
          completionHandler(nil)
          return
        }
        completionHandler(request)
      }
      func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
      ) {
        self.response = response as? HTTPURLResponse
        completionHandler(.allow)
      }
      func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= maximum - self.data.count else {
          tooLarge = true
          dataTask.cancel()
          return
        }
        self.data.append(data)
      }
      func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
      ) {
        self.error = error
        done.signal()
      }
    }
    let task = Task(maximum: maximum)
    let session = URLSession(configuration: .ephemeral, delegate: task, delegateQueue: nil)
    session.dataTask(
      with: URLRequest(
        url: url, cachePolicy: .reloadIgnoringLocalCacheData,
        timeoutInterval: 120)
    ).resume()
    task.done.wait()
    session.finishTasksAndInvalidate()
    guard !task.refusedRedirect else {
      throw refuse("the release key URL redirected somewhere other than Apple's public FCS service")
    }
    guard let response = task.response, response.statusCode == 200 else {
      throw refuse("the release key URL didn't return HTTP 200")
    }
    if task.error != nil { throw refuse("the release key download failed") }
    guard !task.tooLarge, task.data.count <= maximum else {
      throw refuse("the release key is larger than \(maximum) bytes")
    }
    return task.data
  }
}
