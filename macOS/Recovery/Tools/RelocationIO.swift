import Foundation

/// The Recovery relocation prototype has no device opener. Tests supply a
/// bounded byte store and can interrupt any transfer or durability barrier.
protocol RelocationIO: AnyObject {
  var size: UInt64 { get }
  func read(at: UInt64, count: Int) throws -> Data
  func write(at: UInt64, data: Data) throws
  func sync() throws
}
