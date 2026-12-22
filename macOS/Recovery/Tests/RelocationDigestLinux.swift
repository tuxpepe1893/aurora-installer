#if os(Linux)
  import Foundation

  // Portable fixtures only. The 1TR build uses Sources/Account/RecoveryDigest.swift
  // and CommonCrypto. Do not introduce a runtime dependency into the Recovery app.
  @_silgen_name("SHA256")
  private func sha256Bytes(
    _ data: UnsafeRawPointer?, _ count: Int, _ output: UnsafeMutablePointer<UInt8>
  ) -> UnsafeMutablePointer<UInt8>?

  enum RecoveryDigest {
    static func sha256(_ data: Data) -> String {
      var bytes = [UInt8](repeating: 0, count: 32)
      let success = data.withUnsafeBytes { input in
        bytes.withUnsafeMutableBufferPointer { buffer in
          sha256Bytes(input.baseAddress, input.count, buffer.baseAddress!) == buffer.baseAddress
        }
      }
      precondition(success)
      return bytes.map { String(format: "%02x", $0) }.joined()
    }
  }
#endif
