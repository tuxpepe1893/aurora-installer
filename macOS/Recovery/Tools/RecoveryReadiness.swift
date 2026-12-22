import Foundation

/// Pure diagnostics for one macOS and one Aurora startup container. This tool
/// has no live collector. It accepts observations for comparison, never a
/// request to authorize removal. Its output contains only fixed messages.
struct RecoveryReadiness: Equatable, CustomStringConvertible {
  enum Issue: String, CaseIterable, Error {
    case layout = "The disk does not identify one macOS installation and one Aurora installation."
    case changed =
      "The reviewed layout or a Recovery identity changed. Discard the earlier reading."
    case identities = "The physical stores, APFS containers or volume identities are ambiguous."
    case macOS =
      "The macOS System, Data, Preboot and paired Recovery set is incomplete or ambiguous."
    case aurora = "Aurora’s System, Data, Preboot and paired Recovery do not form one retained set."
    case system = "A separate, unchanged Apple System Recovery partition could not be confirmed."
    case pairing = "The current power-button Recovery session could not be tied to Aurora."
    case startup = "Aurora could not be confirmed as the default startup disk."
    case account =
      "The report cannot confirm a finalized recovery account for this Aurora installation."
    case metadata = "Aurora’s installed System and owner-specific Preboot records are unconfirmed."
    case inventory = "The APFS user records could not be tied to Aurora Data or were ambiguous."
    case owner = "The finalized account is missing a local APFS volume owner record on Aurora Data."
    case key = "Aurora Data has no recognized personal or iCloud recovery record."
    case activation =
      "Find My or Activation Lock is on, or the available evidence cannot confirm both are off."
    case enrollment =
      "A supported enrollment and a usable recovery key for Aurora Data remain unproven."
    case standalone =
      "Access today cannot establish that the owner can open Terminal in Aurora’s paired Recovery after macOS removal."
    case confirmation =
      "Only the owner at the Mac can confirm the operation and authenticate in person."
    case release = "Aurora has disabled macOS removal pending hardware qualification in issue #423."
  }

  /// Projections of existing Recovery inputs. No password, key, NVRAM values
  /// or claim about successful authentication belongs in this report.
  struct Session {
    var inRecovery: Bool
    var effectiveUID: UInt32
    var policy: String
  }

  struct Account {
    var phase: String
    var generatedUID: String
    var systemUUID: String
    var groupUUID: String
    var dataUUID: String
    var prebootUUID: String
    var readiness: WholeDiskRecoveryReadiness?
  }

  struct DataUsers {
    var dataUUID: String
    var plist: [String: Any]
  }

  struct Evidence {
    var session: Session?
    var defaultGroupUUID: String?
    var account: Account?
    var users: DataUsers?
    var nvramKeys: Set<String>?
    var hardwareProfile: [[String: Any]]?
  }

  let issues: [Issue]

  private init(_ issues: Set<Issue>) {
    self.issues = Issue.allCases.filter { issues.contains($0) }
  }

  var description: String {
    let paths = [
      "Keep macOS installed. This report cannot authorize removal.",
      "Removing macOS would also remove its paired Recovery.",
      "Apple System Recovery must remain unchanged as a separate fallback.",
      "Aurora must retain its own paired Recovery for startup security changes.",
    ]
    return (paths + issues.map(\.rawValue)).joined(separator: "\n")
  }

  static func report(
    reviewed: WholeDiskLayout, current: WholeDiskLayout, installation: WholeDiskInstallation,
    evidence: Evidence = Evidence()
  ) -> Self {
    // No pre-removal metadata can satisfy any of these independent checks.
    var issues: Set<Issue> = [.enrollment, .standalone, .confirmation]
    if !MacOSRemoval.isEnabled { issues.insert(.release) }
    if reviewed != current { issues.insert(.changed) }
    if !paired(evidence.session, group: installation.groupUUID) { issues.insert(.pairing) }
    if evidence.defaultGroupUUID != installation.groupUUID { issues.insert(.startup) }
    if !activationOff(evidence) { issues.insert(.activation) }

    do {
      let before = try inspect(reviewed, installation)
      let now = try inspect(current, installation)
      // Compare entire observed containers, including transient fields that
      // are deliberately absent from the persistent identity checks.
      if before.systemRecovery != now.systemRecovery || before.plan.kept.last != now.plan.kept.last
      {
        issues.insert(.system)
      }
      if before.aurora != now.aurora { issues.insert(.aurora) }
      try MacOSRemoval.requireUnchanged(before.plan, now: current, installation: installation)
      inspectOwner(evidence, installation, now.aurora, issues: &issues)
    } catch let issue as Issue {
      issues.insert(issue)
    } catch {
      // Planner refusals can contain user-chosen volume names.
      issues.insert(.changed)
    }
    return Self(issues)
  }

  private static func paired(_ session: Session?, group: String) -> Bool {
    guard let session,
      EnrollmentGate.issue(
        isRecovery: session.inRecovery, isRoot: session.effectiveUID == 0, policy: session.policy
      ) == nil
    else { return false }
    let lines = session.policy.split(whereSeparator: { $0.isNewline })
      .map { $0.trimmingCharacters(in: .whitespaces) }
    let operating = "Operating on Volume Group UUID "
    let targets = lines.filter { $0.hasPrefix(operating) }
    func fields(_ names: Set<String>) -> [String] {
      lines.compactMap { line in
        guard let colon = line.firstIndex(of: ":"),
          names.contains(line[..<colon].trimmingCharacters(in: .whitespaces))
        else { return nil }
        return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      }
    }
    return targets == [operating + group] && fields(["Volume Group UUID (vuid)"]) == [group]
      && fields(["OS Pairing Status", "Pairing"]) == ["Paired"]
  }

  private static func activationOff(_ evidence: Evidence) -> Bool {
    guard let keys = evidence.nvramKeys, !keys.isEmpty, !keys.contains(""),
      let profile = evidence.hardwareProfile,
      profile.allSatisfy({ ($0["_items"] as? [[String: Any]])?.isEmpty == false })
    else { return false }
    let names = Dictionary(uniqueKeysWithValues: keys.map { ($0, true) })
    return !MacOSRemoval.activationLockBlocked(nvram: names, hardwareProfile: profile)
  }

  private struct Inventory {
    let plan: MacOSRemovalPlan
    let aurora: WholeDiskContainer
    let systemRecovery: WholeDiskContainer
  }

  private static func inspect(_ layout: WholeDiskLayout, _ installation: WholeDiskInstallation)
    throws -> Inventory
  {
    let parts = layout.partitions
    let stores = layout.containers
    // Also validate directly constructed fixtures before any use of .end.
    guard !layout.disk.isEmpty,
      parts.allSatisfy({
        $0.size > 0 && $0.offset < layout.diskSize && $0.size <= layout.diskSize - $0.offset
      })
    else { throw Issue.layout }
    let identifiers = parts.map(\.identifier) + stores.map(\.reference) + [layout.disk]
    let volumes = stores.flatMap(\.volumes)
    let ids = parts.map(\.uuid) + stores.map(\.uuid) + volumes.map(\.uuid)
    guard !identifiers.contains(""), Set(identifiers).count == identifiers.count,
      ids.allSatisfy(validUUID), Set(ids).count == ids.count,
      Set(stores.map(\.storeUUID)).count == stores.count
    else { throw Issue.identities }
    // Count Recovery by physical store. The iSC can carry a Recovery of
    // its own, and Apple System Recovery can have a separate Update volume.
    func auxiliaryRoles(_ container: WholeDiskContainer, _ allowed: Set<String>) -> Bool {
      guard !container.isStartupContainer,
        container.volumes.allSatisfy({
          $0.group == nil && $0.roles.count == 1 && allowed.contains($0.roles[0])
        })
      else { return false }
      return Set(container.volumes.flatMap(\.roles)).count == container.volumes.count
    }
    let startupParts = parts.filter { $0.type == "Apple_APFS" }
    let recoveryParts = parts.filter { $0.type == "Apple_APFS_Recovery" }
    guard recoveryParts.count == 1, let recovery = recoveryParts.first,
      let apple = stores.first(where: { $0.storeUUID == recovery.uuid }),
      auxiliaryRoles(apple, ["Recovery", "Update"]),
      apple.volumes.contains(where: { $0.roles == ["Recovery"] })
    else { throw Issue.system }
    guard startupParts.count == 2, stores.count == 4,
      let isc = parts.first(where: { $0.type == "Apple_APFS_ISC" }),
      let system = stores.first(where: { $0.storeUUID == isc.uuid }),
      auxiliaryRoles(system, ["Preboot", "xART", "Hardware", "Recovery"])
    else { throw Issue.layout }

    // Attribute missing or ambiguous Recovery to the relevant store even
    // when the planner also refuses that inventory.
    let startup = stores.filter { c in startupParts.contains { $0.uuid == c.storeUUID } }
    guard startup.count == 2,
      let aurora = startup.first(where: { c in
        c.volumes.contains { $0.uuid == installation.systemUUID && $0.roles == ["System"] }
      }),
      let macOS = startup.first(where: { $0.storeUUID != aurora.storeUUID }), macOS.looksLikeMacOS
    else { throw Issue.layout }
    // A group may share its own Data UUID. It must never point into a
    // different role, another installation or the fallback container.
    func group(_ container: WholeDiskContainer) -> String? {
      guard container.macOSProblem == nil,
        let data = container.volumes.first(where: { $0.roles == ["Data"] }),
        let group = data.group, validUUID(group), group == data.uuid || !ids.contains(group),
        container.volumes.contains(where: { $0.roles == ["Recovery"] }),
        container.volumes.contains(where: { $0.roles == ["Preboot"] }),
        volumes.filter({ $0.group == group }).count == 2,
        container.volumes.allSatisfy({
          $0.roles == ["System"] || $0.roles == ["Data"] || $0.group == nil
        })
      else { return nil }
      return group
    }
    guard let original = group(macOS) else { throw Issue.macOS }
    // WholeDiskLayout.parse probes the Aurora marker only for containers
    // with Update. An unmarked second macOS must not look like Aurora.
    guard !aurora.looksLikeMacOS, group(aurora) == installation.groupUUID,
      original != installation.groupUUID
    else {
      throw Issue.aurora
    }
    guard let plan = try? MacOSRemoval.plan(layout, installation: installation),
      plan.macOS == macOS, plan.installationStoreUUID == aurora.storeUUID
    else { throw Issue.layout }
    return Inventory(plan: plan, aurora: aurora, systemRecovery: apple)
  }

  private static func validUUID(_ raw: String) -> Bool {
    UUID(uuidString: raw)?.uuidString == raw && raw != "00000000-0000-0000-0000-000000000000"
  }

  private static func inspectOwner(
    _ evidence: Evidence, _ installation: WholeDiskInstallation, _ aurora: WholeDiskContainer,
    issues: inout Set<Issue>
  ) {
    guard let account = evidence.account, MacOSRemoval.ownerGate(phase: account.phase) == nil,
      account.systemUUID == installation.systemUUID, account.groupUUID == installation.groupUUID,
      aurora.volumes.contains(where: { $0.uuid == account.dataUUID && $0.roles == ["Data"] }),
      aurora.volumes.contains(where: { $0.uuid == account.prebootUUID && $0.roles == ["Preboot"] })
    else {
      issues.insert(.account)
      return
    }
    guard let users = evidence.users, users.dataUUID == account.dataUUID,
      let records = MacOSRemoval.RecoveryUsers(
        generatedUID: account.generatedUID, usersPlist: users.plist)
    else {
      issues.insert(.inventory)
      return
    }
    if !records.hasLocalOwner { issues.insert(.owner) }
    if !records.hasRecoveryRecord { issues.insert(.key) }
    guard let metadata = account.readiness else {
      issues.insert(.metadata)
      return
    }
    do {
      try MacOSRemoval.requireRecoveryReady(
        metadata, owner: "", generatedUID: account.generatedUID, usersPlist: users.plist)
    } catch {
      if metadata.hasInstallMarker || metadata.hasDisabledSystemVersion
        || !metadata.hasSystemVersion
        || !metadata.missingPrebootFiles.isEmpty
        || (records.hasLocalOwner && records.hasRecoveryRecord)
      {
        issues.insert(.metadata)
      }
    }
  }
}
