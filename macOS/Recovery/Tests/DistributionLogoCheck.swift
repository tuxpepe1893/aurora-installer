@main struct DistributionLogoCheck {
  static func main() {
    let expected: [(system: String, logo: String?)] = [
      ("Omarchy Aurora", "omarchy"), ("Omarchy", "omarchy"),
      ("Aurora Fedora Remix", "fedora"), ("Fedora Remix", "fedora"),
      ("Aurora Arch Linux ARM", "arch"), ("Aurora ALARM", "arch"),
      ("Aurora NixOS", "nixos"), ("Aurora Debian Testing", "debian"),
      ("Aurora Ubuntu", "ubuntu"), ("Aurora", nil),
    ]
    for (system, logo) in expected {
      let found = DistributionLogo.name(forSystem: system)
      precondition(found == logo, "\(system): \(found ?? "no logo")")
    }
    print("Distribution logo check passed")
  }
}
