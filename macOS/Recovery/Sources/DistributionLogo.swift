/// Which bundled distribution logo belongs to a system, by its display name.
enum DistributionLogo {
  static func name(forSystem system: String) -> String? {
    let lower = system.lowercased()
    // Omarchy goes before Arch: its name contains "arch".
    let marks = [
      ("omarchy", "omarchy"), ("fedora", "fedora"), ("arch", "arch"), ("alarm", "arch"),
      ("nix", "nixos"), ("debian", "debian"), ("ubuntu", "ubuntu"),
    ]
    return marks.first { lower.contains($0.0) }?.1
  }
}
