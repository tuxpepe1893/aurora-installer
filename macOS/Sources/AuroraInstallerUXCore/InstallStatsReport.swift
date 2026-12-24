import Foundation

/// What an install report says about this Mac and this release. Every value is
/// shared by all Macs of the model or everyone installing the release.
public struct InstallStatsFacts: Codable, Equatable, Sendable {
  public let installer: String
  public let channel: String
  /// The signed catalog's sequence number: it names the published release, and
  /// with it the Stage 1 and Stage 2 versions.
  public let release: UInt64
  public let distro: String
  public let desktop: String
  public let model: String
  public let chip: String
  public let macOS: String

  /// Nil when a value isn't in the expected shape, so nothing unexpected can
  /// be sent. `chip` is macOS's brand string, such as "Apple M4 Pro".
  public init?(
    installer: String, channel: String, release: UInt64, profile: String, model: String,
    chip: String, macOS: String
  ) {
    let chipName = chip.hasPrefix("Apple ") ? String(chip.dropFirst(6)) : chip
    func matches(_ value: String, _ pattern: String) -> Bool {
      value.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }
    guard matches(installer, "[0-9]{1,3}\\.[0-9]{1,3}\\.[0-9]{1,3}"),
      ["stable", "rc", "testing", "edge"].contains(channel),
      release > 0, release < 100_000_000_000,
      matches(profile, "[a-z]{1,16}-[a-z]{1,16}"),
      matches(model, "(Mac|MacBookAir|MacBookPro|Macmini|iMac)[0-9]{1,2},[0-9]{1,2}"),
      matches(chipName, "M[1-9]( Pro| Max| Ultra)?|A[0-9]{2} Pro"),
      matches(macOS, "[0-9]{2}(\\.[0-9]{1,2}){0,2}")
    else { return nil }
    self.installer = installer
    self.channel = channel
    self.release = release
    let parts = profile.split(separator: "-")
    distro = String(parts[0])
    desktop = String(parts[1])
    self.model = model
    self.chip = chipName
    self.macOS = macOS
  }
}

/// The steps the Install screen lists (`PlainLanguage.installSteps`), by the
/// names the statistics service accepts.
public enum InstallStatsPhase: String, CaseIterable, Codable, Sendable {
  case gettingReady = "getting_ready"
  case checkingMac = "checking_mac"
  case makingRoom = "making_room"
  case copying
  case firstStartup = "first_startup"

  init(step: Int) {
    self = Self.allCases[min(max(step, 0), Self.allCases.count - 1)]
  }
}

/// When each step of one installation began.
struct InstallStatsClock: Sendable {
  private let startedAt: Date
  private var starts: [(phase: InstallStatsPhase, at: Date)]
  /// False for a resumed installation: its earlier steps are replayed all at
  /// once, so when each one began isn't known.
  private let timesSteps: Bool

  init(startedAt: Date, timesSteps: Bool = true) {
    self.startedAt = startedAt
    self.timesSteps = timesSteps
    starts = [(.gettingReady, startedAt)]
  }

  var current: InstallStatsPhase { starts.last?.phase ?? .gettingReady }

  /// Steps only move forward; a repeated or earlier step changes nothing.
  mutating func entered(step: Int, at date: Date = Date()) {
    let phase = InstallStatsPhase(step: step)
    let order = InstallStatsPhase.allCases
    guard order.firstIndex(of: phase)! > order.firstIndex(of: current)! else { return }
    starts.append((phase, date))
  }

  func totalSeconds(until end: Date) -> Int { Self.rounded(end.timeIntervalSince(startedAt)) }

  func phaseSeconds(until end: Date) -> [String: Int] {
    guard timesSteps else { return [:] }
    var result = [String: Int]()
    for (index, start) in starts.enumerated() {
      let next = index + 1 < starts.count ? starts[index + 1].at : end
      result[start.phase.rawValue] = Self.rounded(next.timeIntervalSince(start.at))
    }
    return result
  }

  /// To the nearest 10 seconds, within a day.
  private static func rounded(_ seconds: TimeInterval) -> Int {
    Int((min(max(seconds, 0), 86_400) / 10).rounded()) * 10
  }
}

/// How the installation gets its space, or what it renews.
public enum InstallStatsMode: String, Codable, Sendable {
  /// Another system gives up space.
  case alongside
  case freeSpace = "free_space"
  case reinstall
  case bootUpdate = "boot_update"
}

/// What an installation's report needs, kept on this Mac beside the saved job
/// until the result is known: an installation can finish after a restart or
/// after Try again, when the plan and the choice are gone from memory. Without
/// a yes it is never sent.
struct SavedInstallStats: Codable, Equatable, Sendable {
  struct Failure: Codable, Equatable, Sendable {
    let phase: InstallStatsPhase
    /// Nil in a record an older version of the app saved.
    var reason: InstallStatsFailureReason?
    let endedAt: Date
  }

  let reportID: UUID
  let facts: InstallStatsFacts
  let mode: InstallStatsMode
  let encrypted: Bool
  let linuxBytes: UInt64
  let startedAt: Date
  /// Nil until the person answers; the installer asks once, at the end. After
  /// a no there is no record.
  var shares: Bool?
  /// A failure the person can still continue from. It is the result only if
  /// they start over instead.
  var failure: Failure?
}

/// The question at the end of an installation whose report the person hasn't
/// decided about. Nothing is sent unless the answer is Share.
public struct InstallStatsQuestion: Equatable, Sendable {
  /// The report as it will be sent. For a failure the installation can still
  /// continue from, the result is left open.
  public let report: String
  public let resultIsKnown: Bool

  public init(report: String, resultIsKnown: Bool) {
    self.report = report
    self.resultIsKnown = resultIsKnown
  }
}

/// The one report the installer sends when the person chose to share it.
/// https://github.com/aurora-silicon/telemetry/blob/main/PRIVACY.md lists the
/// same fields; the service refuses a report with any other.
public struct InstallStatsReport: Encodable, Equatable, Sendable {
  let type = "install"
  let schema = 1
  let reportID: String
  let outcome: String
  let failedPhase: String?
  let failedReason: String?
  let mode: String
  /// Nil for a boot loader update, which leaves the disk as it is.
  let encrypted: Bool?
  let installer: String
  let channel: String
  let release: UInt64
  let distro: String
  let desktop: String
  let model: String
  let chip: String
  let macOS: String
  let diskGB: Int
  let seconds: Int
  let phaseSeconds: [String: Int]

  enum CodingKeys: String, CodingKey {
    case type, schema, outcome, mode, encrypted, installer, channel, release, distro, desktop, model
    case chip, seconds
    case reportID = "report_id"
    case failedPhase = "failed_phase"
    case failedReason = "failed_reason"
    case macOS = "macos"
    case diskGB = "disk_gb"
    case phaseSeconds = "phase_seconds"
  }

  /// `failedPhase` nil means the installer finished.
  init(
    facts: InstallStatsFacts, mode: InstallStatsMode, encrypted: Bool, linuxBytes: UInt64,
    failedPhase: InstallStatsPhase?, failedReason: InstallStatsFailureReason? = nil,
    clock: InstallStatsClock, endedAt: Date, id: UUID = UUID()
  ) {
    reportID = id.uuidString.lowercased()
    outcome = failedPhase == nil ? "completed" : "failed"
    self.failedPhase = failedPhase?.rawValue
    self.failedReason = failedPhase == nil ? nil : failedReason?.rawValue
    self.mode = mode.rawValue
    self.encrypted = mode == .bootUpdate ? nil : encrypted
    installer = facts.installer
    channel = facts.channel
    release = facts.release
    distro = facts.distro
    desktop = facts.desktop
    model = facts.model
    chip = facts.chip
    macOS = facts.macOS
    diskGB = Self.roundedGB(linuxBytes)
    seconds = clock.totalSeconds(until: endedAt)
    phaseSeconds = clock.phaseSeconds(until: endedAt)
  }

  /// To the nearest 10 GB, never 0.
  static func roundedGB(_ bytes: UInt64) -> Int {
    max(10, Int((Double(bytes) / 10_000_000_000).rounded()) * 10)
  }

  public func body() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(self)
  }

  /// The finished report, laid out for the person to read.
  var readable: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
  }

  /// The report as the person sees it before installing. What isn't known yet
  /// says so; everything else is the value that will be sent.
  public static func preview(
    facts: InstallStatsFacts, mode: InstallStatsMode, encrypted: Bool, linuxBytes: UInt64
  ) -> String {
    let start = Date(timeIntervalSinceReferenceDate: 0)
    let sample = InstallStatsReport(
      facts: facts, mode: mode, encrypted: encrypted, linuxBytes: linuxBytes,
      failedPhase: .gettingReady, failedReason: .other,
      clock: InstallStatsClock(startedAt: start), endedAt: start)
    guard let body = try? sample.body(),
      var fields = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    else { return "" }
    fields["report_id"] = "random, new for each installation"
    fields["outcome"] = "completed or failed"
    fields["failed_phase"] = "only if it fails: the step that stopped"
    fields["failed_reason"] = "only if it fails: one word from a fixed list"
    fields["seconds"] = "total time, rounded to 10 seconds"
    fields["phase_seconds"] = "time for each step, rounded to 10 seconds"
    guard
      let text = try? JSONSerialization.data(
        withJSONObject: fields, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else { return "" }
    return String(decoding: text, as: UTF8.self)
  }
}
