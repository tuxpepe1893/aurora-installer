// SPDX-License-Identifier: MIT
// Write only new files under a fresh directory, verify them, then rename
// within the volume. A previous startup file is retained before replacement.
@_extern(c, "mkdir") private func makeDirectory(_ path: UnsafePointer<CChar>, _ mode: UInt16)
  -> Int32
@_extern(c, "fsync") private func syncRegular(_ fd: Int32) -> Int32
@_extern(c, "rename") private func moveFile(
  _ from: UnsafePointer<CChar>, _ to: UnsafePointer<CChar>
) -> Int32

private func directory(_ path: String) -> Bool {
  nodeType(path) == 0 && path.withCString { makeDirectory($0, 0o755) } == 0 && nodeType(path) == 1
}

func validParents(_ base: String, _ relative: String, create: Bool = false) -> Bool {
  guard nodeType(base) == 1 else { return false }
  var current = base
  let parts = Bytes(relative.utf8).split(separator: 47, omittingEmptySubsequences: false)
  for i in parts.indices {
    let element = Bytes(parts[i])
    guard !element.isEmpty, element != [46], element != [46, 46], !element.contains(0) else {
      return false
    }
    if i == parts.count - 1 { break }
    current += "/" + utf8(element)
    let type = nodeType(current)
    if type != 1 && !(create && type == 0 && directory(current)) { return false }
  }
  return true
}

private func store(_ path: String, data: Bytes, executable: Bool = false) -> Bool {
  guard nodeType(path) == 0, !data.isEmpty, data.count <= 32 << 20 else { return false }
  let fd = createFile(path, executable: executable)
  guard fd >= 0 else { return false }
  let written = data.withUnsafeBytes { buffer in
    var count = 0
    while count < buffer.count {
      let n = writeFile(
        fd, buffer.baseAddress!.advanced(by: count), buffer.count - count, Int64(count))
      if n < 0 && lastError().pointee == 4 { continue }
      guard n > 0 && n <= buffer.count - count else { return false }
      count += n
    }
    return syncRegular(fd) == 0
  }
  let closed = closeFile(fd)
  return written && closed == 0 && nodeType(path) == 2 && fileDigest(path) == digest(data)
}

private func replace(_ a: String, _ b: String) -> Bool {
  a.withCString { from in b.withCString { to in moveFile(from, to) == 0 } }
}

private struct Change {
  let destination: String
  let copy: String
  let backup: String
  let before: Bytes?
  let after: Bytes?

  func matches(_ path: String, _ expected: Bytes?) -> Bool {
    guard let hash = expected else { return nodeType(path) == 0 }
    return nodeType(path) == 2 && fileDigest(path) == hash
  }

  func activate() -> Bool {
    guard matches(destination, before) else { return false }
    if after == nil {
      return replace(destination, backup) && matches(backup, before) && matches(destination, nil)
    }
    return matches(copy, after) && replace(copy, destination) && matches(destination, after)
  }

  func restore() -> Bool {
    guard matches(destination, after) else { return matches(destination, before) }
    if before == nil { return replace(destination, copy) && matches(destination, nil) }
    return matches(backup, before) && replace(backup, destination) && matches(destination, before)
  }
}

struct StagedFiles {
  let esp: String
  let system: String
  let team: String
  let previousApp: Bool
  private let efiStage: String
  private let appStage: String
  private var changes: [Change] = []

  init?(esp: String, system: String, media: Images, identifiers: Bytes) {
    guard let unique = newIdentifier(), !same(esp, system) else { return nil }
    self.esp = esp
    self.system = system
    team = media.team
    let stage = "/.aurora-reset-" + utf8(unique)
    efiStage = esp + stage
    appStage = system + stage
    let app = system + "/" + recoveryName
    previousApp = nodeType(app) == 1
    guard nodeType(app) == 0 || (previousApp && verifyApplication(app, team: team)),
      directory(efiStage), directory(appStage)
    else { return nil }

    // Restore the complete signed app. The configuration, account, keys,
    // retained firmware and original installation receipt live outside it.
    for asset in media.assets where asset.isRecovery {
      guard validParents(appStage, asset.path, create: true), let bytes = asset.read(media.folder),
        store(
          appStage + "/" + asset.path, data: bytes, executable: same(asset.path, recoveryExecutable)
        )
      else { return nil }
    }
    guard verifyApplication(appStage + "/" + recoveryName, team: team),
      stageFile("aurora/install-ids", data: identifiers),
      stageFile("aurora/grub-" + utf8(media.bootID) + ".env", data: nil)
    else { return nil }
    for final in [false, true] {
      for asset in media.assets where !asset.isRecovery {
        if same(asset.path, "EFI/BOOT/BOOTAA64.EFI") != final { continue }
        guard let bytes = asset.read(media.folder), stageFile(asset.path, data: bytes) else {
          return nil
        }
      }
    }
  }

  private mutating func stageFile(_ name: String, data: Bytes?) -> Bool {
    guard validParents(esp, name, create: true) else { return false }
    let path = esp + "/" + name
    let copy = efiStage + "/new-" + String(changes.count)
    let backup = efiStage + "/prior-" + String(changes.count)
    var previous: Bytes?
    if nodeType(path) != 0 {
      guard nodeType(path) == 2, let old = fileBytes(path, limit: 32 << 20) else { return false }
      previous = digest(old)
      if let data {
        if old == data { return true }
        if !store(backup, data: old) { return false }
      }
    } else if data == nil {
      return true
    }
    if let data, !store(copy, data: data) { return false }
    changes.append(
      Change(
        destination: path, copy: copy, backup: backup, before: previous, after: data.map(digest)))
    return true
  }

  func activate() -> Bool {
    let bundle = system + "/" + recoveryName
    let prepared = appStage + "/" + recoveryName
    guard verifyApplication(prepared, team: team),
      exchangeApps(prepared, bundle, replacing: previousApp)
    else { return false }
    var count = 0
    if verifyApplication(bundle, team: team) {
      for item in changes {
        count += 1
        if !item.activate() { break }
        if count == changes.count { return true }
      }
      if changes.isEmpty { return true }
    }
    // Best effort only. A failed run never claims a successful installation.
    while count > 0 {
      count -= 1
      _ = changes[count].restore()
    }
    _ = exchangeApps(bundle, prepared, replacing: previousApp)
    return false
  }
}

func installedFiles(_ media: Images, esp: String, system: String, identifiers: Bytes) -> Bool {
  for asset in media.assets {
    let root = asset.isRecovery ? system : esp
    guard validParents(root, asset.path), nodeType(root + "/" + asset.path) == 2,
      fileDigest(root + "/" + asset.path) == asset.hash
    else { return false }
  }
  return verifyApplication(system + "/" + recoveryName, team: media.team)
    && fileBytes(esp + "/aurora/install-ids", limit: 4096) == identifiers
    && nodeType(esp + "/aurora/grub-" + utf8(media.bootID) + ".env") == 0
}
