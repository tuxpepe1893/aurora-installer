// SPDX-License-Identifier: MIT
// All interactive choices are native AppKit dialogs in recoveryOS. The
// first button is always a safe exit, including for the last review.
private func newAlert(_ title: String, _ body: String) -> Obj {
  let alert = get(cls("NSAlert"), "new")
  set(alert, "setMessageText:", ns(title))
  set(alert, "setInformativeText:", ns(body))
  return alert
}

func ask(_ title: String, _ body: String, _ choices: [String]) -> Int {
  guard let alert = newAlert(title, body) else { return -1 }
  defer { invoke(alert, "release") }
  for choice in choices {
    guard get(alert, "addButtonWithTitle:", ns(choice)) != nil else { return -1 }
  }
  let response = number(alert, "runModal")
  return (1000...1002).contains(response) ? response - 1000 : -1
}

func notice(_ title: String, _ body: String) {
  _ = ask(title, body, ["Close"])
}

func confirm(_ title: String, _ body: String, _ phrase: String) -> Bool {
  guard let alert = newAlert(title, body) else { return false }
  defer { invoke(alert, "release") }
  guard get(alert, "addButtonWithTitle:", ns("Cancel")) != nil,
    get(alert, "addButtonWithTitle:", ns("Install and Restart")) != nil,
    let field = get(
      cls("NSTextField"), "textFieldWithString:", ns("                                    "))
  else { return false }
  invoke(field, "sizeToFit")
  set(field, "setStringValue:", ns(""))
  set(field, "setPlaceholderString:", ns(phrase))
  set(alert, "setAccessoryView:", field)
  let window = get(alert, "window")
  set(window, "setInitialFirstResponder:", field)
  guard number(alert, "runModal") == 1001, let input = textOf(get(field, "stringValue"))
  else { return false }
  return same(input, phrase)
}

struct Progress {
  private let alert: Obj
  private let field: Obj
  private var prior = -1

  init(_ stage: String) {
    alert = newAlert(stage, "Keep the power adapter and the installer connected.")
    field = get(
      cls("NSTextField"), "labelWithString:", ns("Preparing the installation                  "))
    invoke(field, "sizeToFit")
    set(alert, "setAccessoryView:", field)
    let button = get(alert, "addButtonWithTitle:", ns("Working…"))
    send((@convention(c) (Obj, Obj, Bool) -> Void).self)(button, sel("setEnabled:"), false)
    let window = get(alert, "window")
    invoke(window, "center")
    set(window, "makeKeyAndOrderFront:", nil)
    update(0, 1)
  }

  mutating func update(_ current: Int, _ total: Int) {
    let value = 100 * current / total
    guard value != prior else { return }
    prior = value
    let pool = poolPush()
    defer { poolPop(pool) }
    set(field, "setStringValue:", ns(String(value) + "% complete"))
    invoke(get(alert, "window"), "displayIfNeeded")
    let next = send((@convention(c) (Obj, Obj, Double) -> Obj).self)(
      cls("NSDate"), sel("dateWithTimeIntervalSinceNow:"), 0.001)
    set(get(cls("NSRunLoop"), "currentRunLoop"), "runUntilDate:", next)
  }

  func close() {
    set(get(alert, "window"), "orderOut:", nil)
    invoke(alert, "release")
  }
}

@_cdecl("main")
public func pickerMain(_ argc: Int32, _ argv: UnsafePointer<UnsafePointer<CChar>?>) -> Int32 {
  let pool = poolPush()
  defer { poolPop(pool) }
  guard let app = get(cls("NSApplication"), "sharedApplication") else { return 1 }
  invoke(app, "finishLaunching")
  guard let path = textOf(get(get(cls("NSBundle"), "mainBundle"), "bundlePath")),
    let folder = externalVolume(path), effectiveUser() == 0
  else {
    notice(
      "Start in Apple Recovery",
      "Shut down, connect the USB, then hold the power button until startup options appear. Select Install Aurora Fedora."
    )
    return 1
  }
  let process = get(cls("NSProcessInfo"), "processInfo")
  let activity = send((@convention(c) (Obj, Obj, UInt64, Obj) -> Obj).self)(
    process, sel("beginActivityWithOptions:reason:"), 1 << 20, ns("Installing Aurora Fedora"))
  defer { if activity != nil { set(process, "endActivity:", activity) } }
  startInstaller(folder)
  return 0
}
