import Foundation

/// The `aura finish-recovery-account` flow. Startup Disk restarts the Mac by
/// itself, so this command is the explicit second pass that writes and
/// verifies the Recovery metadata once the account is an APFS owner. Every
/// live check is injected so fixtures can drive it;
/// `RecoveryActions.finishRecoveryAccountCommand` wires the real ones.
enum RecoveryAccountFinish {
  /// The limit `RecoveryAccountInstaller.validatePassword` enforces.
  /// readpassphrase
  /// silently truncates input at size-1 bytes, so the prompt buffer is one
  /// byte past the limit and oversized input is rejected instead of setting
  /// or resuming with a truncated password.
  static let maximumPasswordBytes = 4096
  static let promptBufferSize = maximumPasswordBytes + 2

  struct Record: Equatable {
    let username: String
    let phase: String
  }

  /// `account` must be the ownership-checking path: a finalized record it
  /// returns has passed the live APFS ownership check, or the check has
  /// already thrown. `readPassword` and `resume` take the record's username.
  static func perform(
    account: () throws -> Record?,
    readPassword: (String) throws -> Data,
    resume: (String, Data) throws -> Record,
    report: (String) -> Void
  ) throws {
    guard let record = try account() else {
      throw AccountSetupFailure(
        "This installation has no recovery account yet. Open Aurora Installer and choose Utilities → Create Recovery Account… first."
      )
    }
    if record.phase == "finalized" {
      report("Recovery account \(record.username) is already finalized.")
      return
    }
    var password = try readPassword(record.username)
    defer { password.resetBytes(in: 0..<password.count) }
    guard password.count <= maximumPasswordBytes else {
      throw AccountSetupFailure("The password is too long: use at most 4,096 bytes.")
    }
    let final = try resume(record.username, password)
    if final.phase == "finalized" {
      report(
        "Recovery account \(final.username) is finalized and ready to authorize startup security.")
    } else {
      report(
        "Recovery account \(final.username) is still waiting for Startup Disk ownership. Authorize it in Startup Disk, then run this command again after that restart."
      )
    }
  }
}
