#if os(macOS)
  import AuroraFirmware
  import Foundation

  /// Exact ranges of an OS payload that is still on the server, across its
  /// parts. The bytes aren't verified, so they may only stop an installation,
  /// never allow one: every check runs again on the verified download.
  struct NativeRemotePayloadReader: FirmwareRangeReading {
    struct Part: Equatable, Sendable {
      let url: URL
      let offset: Int
      let sizeBytes: Int
    }

    enum Failure: Error, Equatable {
      case invalidRange
      case unexpectedResponse
    }

    typealias Fetch = @Sendable (_ url: URL, _ range: Range<Int>, _ total: Int) async throws -> Data

    static let maximumReadBytes = 8 << 20

    let sizeBytes: Int
    let parts: [Part]
    private let fetch: Fetch

    init(_ artifact: PinnedInstallerArtifact, fetch: @escaping Fetch = Self.live) throws {
      let sources =
        artifact.parts.isEmpty
        ? [(artifact.sourceURL, artifact.expectedSizeBytes)]
        : artifact.parts.map { ($0.sourceURL, $0.expectedSizeBytes) }
      var parts = [Part]()
      var end = 0
      for (url, size) in sources {
        guard let size = Int(exactly: size), size <= Int.max - end else {
          throw Failure.invalidRange
        }
        parts.append(Part(url: url, offset: end, sizeBytes: size))
        end += size
      }
      self.parts = parts
      self.fetch = fetch
      sizeBytes = end
    }

    func read(offset: Int, count: Int) async throws -> Data {
      guard offset >= 0, count > 0, count <= Self.maximumReadBytes, offset <= sizeBytes - count
      else { throw Failure.invalidRange }
      var data = Data()
      data.reserveCapacity(count)
      for part in parts {
        let start = max(offset, part.offset)
        let end = min(offset + count, part.offset + part.sizeBytes)
        guard start < end else { continue }
        let bytes = try await fetch(
          part.url, (start - part.offset)..<(end - part.offset), part.sizeBytes)
        guard bytes.count == end - start else { throw Failure.unexpectedResponse }
        data.append(bytes)
      }
      guard data.count == count else { throw Failure.unexpectedResponse }
      return data
    }

    @Sendable static func live(_ url: URL, _ range: Range<Int>, _ total: Int) async throws -> Data {
      var request = URLRequest(url: url)
      request.timeoutInterval = 15
      request.cachePolicy = .reloadIgnoringLocalCacheData
      request.setValue(
        "bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      let (stream, response) = try await URLSession.shared.bytes(for: request)
      guard let response = response as? HTTPURLResponse, response.url?.scheme == "https",
        response.statusCode == 206,
        response.value(forHTTPHeaderField: "Content-Range")
          == "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(total)"
      else {
        stream.task.cancel()
        throw Failure.unexpectedResponse
      }
      var data = Data()
      data.reserveCapacity(range.count)
      for try await byte in stream {
        guard data.count < range.count else {
          stream.task.cancel()
          throw Failure.unexpectedResponse
        }
        data.append(byte)
      }
      return data
    }
  }
#endif
