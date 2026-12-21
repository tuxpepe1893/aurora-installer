import Foundation

struct AccountSetupFailure: Error {
  let message: String
  init(_ message: String) { self.message = message }
}

@main struct RecoveryAccountFinishCheck {
  enum Injected: Error { case failure }
  static func main() throws {
    typealias Record = RecoveryAccountFinish.Record

    // readpassphrase truncates silently at size-1, so a full buffer always
    // means oversized input: the buffer must reach one byte past the limit
    // validatePassword enforces (RecoveryAccountCore).
    precondition(RecoveryAccountFinish.maximumPasswordBytes == 4096)
    precondition(
      RecoveryAccountFinish.promptBufferSize - 1 > RecoveryAccountFinish.maximumPasswordBytes)

    // A finalized record was ownership-checked by the account path already:
    // no password prompt, no resume, just the success report.
    var reported = [String]()
    try RecoveryAccountFinish.perform(
      account: { Record(username: "aurora", phase: "finalized") },
      readPassword: { _ in preconditionFailure("Finalized account prompted") },
      resume: { _, _ in preconditionFailure("Finalized account resumed") },
      report: { reported.append($0) })
    precondition(reported == ["Recovery account aurora is already finalized."])

    // A live ownership failure propagates instead of reporting success.
    do {
      try RecoveryAccountFinish.perform(
        account: { throw Injected.failure },
        readPassword: { _ in preconditionFailure("Failed check prompted") },
        resume: { _, _ in preconditionFailure("Failed check resumed") },
        report: { _ in preconditionFailure("Failure reported as success") })
      preconditionFailure("Ownership failure accepted")
    } catch Injected.failure {}

    // No account record at all.
    do {
      try RecoveryAccountFinish.perform(
        account: { nil },
        readPassword: { _ in preconditionFailure("Missing account prompted") },
        resume: { _, _ in preconditionFailure("Missing account resumed") },
        report: { _ in })
      preconditionFailure("Missing account accepted")
    } catch let error as AccountSetupFailure {
      precondition(error.message.contains("no recovery account yet"))
    }

    // Oversized input is rejected before resuming.
    let oversized = Data(repeating: 0x61, count: RecoveryAccountFinish.maximumPasswordBytes + 1)
    do {
      try RecoveryAccountFinish.perform(
        account: { Record(username: "aurora", phase: "prepared") },
        readPassword: { _ in oversized },
        resume: { _, _ in preconditionFailure("Oversized password resumed") },
        report: { _ in preconditionFailure("Oversized password reported") })
      preconditionFailure("Oversized password accepted")
    } catch let error as AccountSetupFailure {
      precondition(error.message.contains("too long"))
      precondition(error.message.contains("4,096"))
    }

    // Exactly 4,096 bytes resumes; an unfinished result asks for Startup Disk.
    var resumed = false
    reported = []
    try RecoveryAccountFinish.perform(
      account: { Record(username: "aurora", phase: "prepared") },
      readPassword: { _ in Data(repeating: 0x61, count: RecoveryAccountFinish.maximumPasswordBytes)
      },
      resume: { _, _ in
        resumed = true
        return Record(username: "aurora", phase: "awaiting-ownership")
      },
      report: { reported.append($0) })
    precondition(resumed)
    precondition(
      reported == [
        "Recovery account aurora is still waiting for Startup Disk ownership. Authorize it in Startup Disk, then run this command again after that restart."
      ])

    // A resume that finalized reports readiness.
    reported = []
    try RecoveryAccountFinish.perform(
      account: { Record(username: "aurora", phase: "awaiting-ownership") },
      readPassword: { _ in Data("correct horse".utf8) },
      resume: { _, _ in Record(username: "aurora", phase: "finalized") },
      report: { reported.append($0) })
    precondition(
      reported == [
        "Recovery account aurora is finalized and ready to authorize startup security."
      ])

    print("RecoveryAccountFinishCheck passed")
  }
}
