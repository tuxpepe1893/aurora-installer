@main struct Check {
  typealias Inputs = RecoveryPrimaryAction.Inputs

  static func resolve(_ inputs: Inputs) -> RecoveryPrimaryAction {
    guard let action = RecoveryPrimaryAction.resolve(inputs) else {
      preconditionFailure("\(inputs.stage) has no primary button")
    }
    return action
  }

  static func main() {
    // Welcome: Continue (or Restore) waits, disabled, for the environment check.
    var welcome = Inputs(stage: .welcome)
    precondition(resolve(welcome) == .init(title: "Continue", isEnabled: true, wait: nil))
    welcome.checkingEnvironment = true
    precondition(resolve(welcome) == .init(title: "Continue", isEnabled: false, wait: .verifying))
    welcome.recoveryInterface = true
    precondition(resolve(welcome) == .init(title: "Restore", isEnabled: false, wait: .verifying))
    precondition(RecoveryPrimaryAction.resolve(Inputs(stage: .installing)) == nil)
    // Continue and Restore also wait while the Recovery tools are prepared.
    welcome = Inputs(stage: .welcome, preparingTools: true)
    precondition(resolve(welcome) == .init(title: "Continue", isEnabled: false, wait: .preparing))
    welcome.recoveryInterface = true
    precondition(resolve(welcome) == .init(title: "Restore", isEnabled: false, wait: .preparing))
    precondition(resolve(Inputs(stage: .complete, preparingTools: true)).wait == nil)

    // Account: the title stays "Create Account" while it waits.
    var account = Inputs(stage: .account, accountFormValid: true)
    precondition(resolve(account) == .init(title: "Create Account", isEnabled: true, wait: nil))
    account.creatingAccount = true
    precondition(
      resolve(account) == .init(title: "Create Account", isEnabled: false, wait: .creatingAccount))
    account.creatingAccount = false
    account.restartingWithoutAccount = true
    precondition(resolve(account).wait == .restarting && !resolve(account).isEnabled)
    account = Inputs(stage: .account, accountAlreadyStarted: true, accountFormValid: false)
    precondition(resolve(account) == .init(title: "Continue", isEnabled: false, wait: nil))

    // Complete: Restart waits for either restart path, including the deferred account.
    var complete = Inputs(stage: .complete)
    precondition(resolve(complete) == .init(title: "Restart", isEnabled: true, wait: nil))
    complete.restartingCompletedSetup = true
    precondition(resolve(complete) == .init(title: "Restart", isEnabled: false, wait: .restarting))
    complete = Inputs(stage: .complete, restartingWithoutAccount: true)
    precondition(resolve(complete).wait == .restarting && !resolve(complete).isEnabled)
    complete = Inputs(stage: .complete, offersAccount: true)
    precondition(resolve(complete).title == "Create Recovery Account")
    // Removing macOS disables primary buttons with .removingMacOS wait; an
    // incomplete removal keeps Restart disabled until verified complete (R3-01).
    complete = Inputs(stage: .complete, removingMacOS: true)
    precondition(
      resolve(complete) == .init(title: "Restart", isEnabled: false, wait: .removingMacOS))
    complete = Inputs(stage: .complete, removalIncomplete: true)
    precondition(resolve(complete) == .init(title: "Restart", isEnabled: false, wait: nil))
    complete = Inputs(stage: .complete, removalIncomplete: true, offersAccount: true)
    precondition(
      resolve(complete) == .init(title: "Create Recovery Account", isEnabled: true, wait: nil))
    complete = Inputs(stage: .complete, accountAlreadyStarted: true, offersAccount: true)
    precondition(resolve(complete).title == "Finish Recovery Account")
    complete.removalIncomplete = true
    precondition(
      resolve(complete) == .init(title: "Finish Recovery Account", isEnabled: true, wait: nil))
    complete.removingMacOS = true
    precondition(
      resolve(complete)
        == .init(title: "Finish Recovery Account", isEnabled: false, wait: .removingMacOS))

    // Every wait has something to tell VoiceOver.
    for wait in [RecoveryWait.verifying, .preparing, .creatingAccount, .restarting, .removingMacOS]
    {
      precondition(wait.announcement.hasSuffix("…") && wait.announcement.count > 3)
    }

    // The account hint only explains the installer's own rules.
    let name: (String) -> Bool = { $0 == "aurora-owner" }
    let password: (String) -> Bool = { !$0.contains("\n") }
    func problem(_ user: String, _ first: String, _ second: String) -> String? {
      RecoveryAccountForm.problem(
        username: user, password: first, confirmation: second, validName: name,
        validPassword: password)
    }
    precondition(problem("", "", "") == nil, "an empty form is not an error")
    precondition(problem("Aurora", "", "") == RecoveryAccountForm.usernameProblem)
    precondition(problem("aurora-owner", "a\nb", "") == RecoveryAccountForm.passwordProblem)
    precondition(problem("aurora-owner", "secret", "sec") == nil, "half-typed confirmation")
    precondition(problem("aurora-owner", "secret", "sex") == RecoveryAccountForm.mismatch)
    precondition(problem("aurora-owner", "secret", "secrets") == RecoveryAccountForm.mismatch)
    precondition(problem("aurora-owner", "secret", "secret") == nil)
    print("PASS primary buttons wait disabled with a steady title; account hints follow the rules")
  }
}
