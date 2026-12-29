// SPDX-License-Identifier: MIT
// Embedded Swift does not import Objective-C frameworks. Use the public
// Objective-C ABI with the *fixed* function type for each message on arm64.
// All selectors and command names come from this executable.
typealias Obj = UnsafeMutableRawPointer?
@_extern(c, "objc_getClass") private func getClass(_ name: UnsafePointer<CChar>) -> Obj
@_extern(c, "sel_registerName") private func getSelector(_ name: UnsafePointer<CChar>) -> Obj
@_extern(c, "objc_msgSend") private func message(_ receiver: Obj, _ sel: Obj) -> Obj
@_extern(c, "objc_autoreleasePoolPush") func poolPush() -> Obj
@_extern(c, "objc_autoreleasePoolPop") func poolPop(_ pool: Obj)
@_extern(c, "geteuid") func effectiveUser() -> UInt32

@inline(never) func send<T>(_ type: T.Type) -> T {
  unsafeBitCast(message as @convention(c) (Obj, Obj) -> Obj, to: type)
}

func cls(_ name: String) -> Obj { name.withCString { getClass($0) } }
func sel(_ name: String) -> Obj { name.withCString { getSelector($0) } }
func get(_ receiver: Obj, _ name: String) -> Obj { message(receiver, sel(name)) }

func get(_ receiver: Obj, _ name: String, _ value: Obj) -> Obj {
  send((@convention(c) (Obj, Obj, Obj) -> Obj).self)(receiver, sel(name), value)
}

func invoke(_ receiver: Obj, _ name: String) {
  send((@convention(c) (Obj, Obj) -> Void).self)(receiver, sel(name))
}

func set(_ receiver: Obj, _ name: String, _ value: Obj) {
  send((@convention(c) (Obj, Obj, Obj) -> Void).self)(receiver, sel(name), value)
}

func flag(_ receiver: Obj, _ name: String, _ value: Obj) -> Bool {
  send((@convention(c) (Obj, Obj, Obj) -> Bool).self)(receiver, sel(name), value)
}

func number(_ receiver: Obj, _ name: String) -> Int {
  send((@convention(c) (Obj, Obj) -> Int).self)(receiver, sel(name))
}

func ns(_ value: String) -> Obj {
  value.withCString {
    send((@convention(c) (Obj, Obj, UnsafePointer<CChar>) -> Obj).self)(
      cls("NSString"), sel("stringWithUTF8String:"), $0)
  }
}

func textOf(_ object: Obj) -> String? {
  guard flag(object, "isKindOfClass:", cls("NSString")), number(object, "length") < 4096,
    let ptr = get(object, "UTF8String")
  else { return nil }
  let result = String(cString: ptr.assumingMemoryBound(to: CChar.self))
  // NSUTF8StringEncoding. Reject embedded NULs instead of truncating paths.
  let count = send((@convention(c) (Obj, Obj, Int) -> Int).self)(
    object, sel("lengthOfBytesUsingEncoding:"), 4)
  return count == result.utf8.count ? result : nil
}

func items(_ object: Obj) -> [Obj]? {
  guard flag(object, "isKindOfClass:", cls("NSArray")) else { return nil }
  let count = number(object, "count")
  guard (0...512).contains(count) else { return nil }
  return (0..<count).map { i in
    send((@convention(c) (Obj, Obj, Int) -> Obj).self)(object, sel("objectAtIndex:"), i)
  }
}

struct Report {
  let object: Obj

  init?(_ data: Obj, serialized: Bool) {
    let result: Obj
    if serialized {
      guard data != nil else { return nil }
      result = send((@convention(c) (Obj, Obj, Obj, Int, Obj, Obj) -> Obj).self)(
        cls("NSPropertyListSerialization"), sel("propertyListWithData:options:format:error:"),
        data, 0, nil, nil)
    } else {
      result = data
    }
    guard flag(result, "isKindOfClass:", cls("NSDictionary")) else { return nil }
    object = result
  }

  private func property(_ key: String) -> Obj { get(object, "objectForKey:", ns(key)) }

  func has(_ key: String) -> Bool { property(key) != nil }

  func field(_ key: String) -> Report? { Report(property(key), serialized: false) }

  func boolean(_ key: String) -> Bool? {
    let item = property(key)
    guard flag(item, "isKindOfClass:", cls("NSNumber")),
      let type = get(item, "objCType")?.assumingMemoryBound(to: CChar.self),
      type.pointee == 99 || type.pointee == 66
    else { return nil }
    return number(item, "longLongValue") == 1
  }

  func string(_ key: String) -> String? { textOf(property(key)) }

  func integer(_ key: String) -> Int? {
    let item = property(key)
    return flag(item, "isKindOfClass:", cls("NSNumber")) ? number(item, "longLongValue") : nil
  }

  func rows(_ key: String) -> [Report]? {
    guard let children = items(property(key)) else { return nil }
    var result: [Report] = []
    for child in children {
      guard let row = Report(child, serialized: false) else { return nil }
      result.append(row)
    }
    return result
  }

  func strings(_ key: String) -> [String]? {
    guard let children = items(property(key)) else { return nil }
    var result: [String] = []
    for child in children {
      guard let value = textOf(child) else { return nil }
      result.append(value)
    }
    return result
  }
}

func jsonReport(_ bytes: Bytes) -> Report? {
  let data = bytes.withUnsafeBytes {
    send((@convention(c) (Obj, Obj, UnsafeRawPointer?, Int) -> Obj).self)(
      cls("NSData"), sel("dataWithBytes:length:"), $0.baseAddress, $0.count)
  }
  guard data != nil else { return nil }
  let value = send((@convention(c) (Obj, Obj, Obj, Int, Obj) -> Obj).self)(
    cls("NSJSONSerialization"), sel("JSONObjectWithData:options:error:"), data, 0, nil)
  return Report(value, serialized: false)
}

func newIdentifier() -> Bytes? {
  guard let value = textOf(get(get(cls("NSUUID"), "UUID"), "UUIDString")) else { return nil }
  let id = lowerASCII(value)
  return isID(id) ? id : nil
}

func children(_ directory: String) -> [String]? {
  let object = send((@convention(c) (Obj, Obj, Obj, Obj) -> Obj).self)(
    get(cls("NSFileManager"), "defaultManager"), sel("contentsOfDirectoryAtPath:error:"),
    ns(directory), nil)
  guard let names = items(object) else { return nil }
  var result: [String] = []
  for entry in names {
    guard let name = textOf(entry) else { return nil }
    result.append(name)
  }
  return result
}

// No shell, environment-derived commands, or terminal input. Successful
// diskutil plist output is parsed separately from diagnostic text.
private func run(_ executable: String, _ arguments: [String], diagnostics: Bool = false) -> Obj {
  guard let task = get(cls("NSTask"), "new") else { return nil }
  defer { invoke(task, "release") }
  guard let pipe = get(cls("NSPipe"), "pipe"),
    let null = get(cls("NSFileHandle"), "fileHandleWithNullDevice"),
    let args = get(cls("NSMutableArray"), "array"),
    let environment = get(cls("NSMutableDictionary"), "dictionary")
  else { return nil }
  let put = send((@convention(c) (Obj, Obj, Obj, Obj) -> Void).self)
  put(environment, sel("setObject:forKey:"), ns("C"), ns("LC_ALL"))
  put(environment, sel("setObject:forKey:"), ns("/usr/bin:/bin:/usr/sbin:/sbin"), ns("PATH"))
  set(task, "setEnvironment:", environment)
  for argument in arguments { set(args, "addObject:", ns(argument)) }
  set(task, "setLaunchPath:", ns(executable))
  set(task, "setArguments:", args)
  set(task, "setStandardInput:", null)
  set(task, "setStandardOutput:", pipe)
  set(task, "setStandardError:", diagnostics ? pipe : null)
  guard flag(task, "launchAndReturnError:", nil) else { return nil }
  let response = get(get(pipe, "fileHandleForReading"), "readDataToEndOfFile")
  invoke(task, "waitUntilExit")
  let status = send((@convention(c) (Obj, Obj) -> Int32).self)(task, sel("terminationStatus"))
  guard status == 0, number(response, "length") <= 16 << 20 else { return nil }
  return response
}

func diskReport(_ arguments: [String]) -> Report? {
  Report(run("/usr/sbin/diskutil", arguments), serialized: true)
}

func diskCommand(_ arguments: [String]) -> Bool {
  run("/usr/sbin/diskutil", arguments) != nil
}

func defaultVolume() -> String? {
  let data = run("/usr/sbin/bless", ["--getBoot", "--plist"])
  return Report(data, serialized: true)?.string("Boot Volume")
}

func verifyApplication(_ path: String, team: String) -> Bool {
  let rule =
    "anchor apple generic and identifier \"org.aurorasilicon.recovery.recovery\""
    + " and certificate 1[field.1.2.840.113635.100.6.2.6]"
    + " and certificate leaf[field.1.2.840.113635.100.6.1.13]"
    + " and certificate leaf[subject.OU] = \"" + team + "\""
  return run(
    "/usr/bin/codesign",
    [
      "--verify", "--deep", "--strict", "--all-architectures", "-R=" + rule, path,
    ]) != nil
}

func commandBytes(_ path: String, _ args: [String], diagnostics: Bool = false) -> Bytes? {
  guard let data = run(path, args, diagnostics: diagnostics),
    let address = get(data, "bytes")
  else { return nil }
  return Bytes(UnsafeRawBufferPointer(start: address, count: number(data, "length")))
}

func changeSystemMount(_ path: String, writable: Bool) -> Bool {
  run("/sbin/mount", ["-u", writable ? "-w" : "-r", path]) != nil
}

func restartAfterInstall() -> Bool {
  run("/sbin/shutdown", ["-r", "now"]) != nil
}
