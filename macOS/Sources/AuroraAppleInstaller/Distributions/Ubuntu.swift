extension DistributionDescriptor {
  /// Canonical's trademark policy requires a factual description rather than
  /// using Ubuntu as a product name (placeholder pending trademark check).
  /// The tile shows our own letter U, not Canonical's logo, which needs its
  /// written permission.
  public static let ubuntu = DistributionDescriptor(
    distribution: .ubuntu, title: "Aurora, based on Ubuntu 26.04", shortTitle: "Ubuntu 26.04",
    desktops: [.gnome, .minimal],
    noticeMarkdown:
      "Aurora, based on Ubuntu 26.04, is not provided or endorsed by Canonical. "
      + "Ubuntu is a registered trademark of Canonical Ltd.",
    payloadLayouts: [.init("ubuntu-btrfs-v1", filesystem: "btrfs")],
    availability: .everyone,
    summary: "Ubuntu 26.04 LTS base", logo: "ubuntu")
}
