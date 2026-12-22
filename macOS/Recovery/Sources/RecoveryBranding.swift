import AppKit
import IOKit

/// What the window shows about the installer and this Mac: the flavour and
/// appearance Stage 1 passed in install-config, the system being installed,
/// the release channel, and this Mac's name and chip.
///
/// Preview builds accept `--preview-flavour=aurora|omarchy`,
/// `--preview-appearance=dark|light`, `--preview-channel=NAME` and
/// `--preview-machine=NAME|CHIP`; Recovery builds ignore them.
enum RecoveryBranding {
  static let flavour: AuroraDesign.Flavour =
    previewValue("--preview-flavour=").flatMap(AuroraDesign.Flavour.init(rawValue:))
    ?? configured { $0.flavour }.flatMap(AuroraDesign.Flavour.init(rawValue:)) ?? .aurora

  /// nil keeps today's behaviour: Recovery is dark.
  static let appearance: AuroraDesign.Appearance? =
    previewValue("--preview-appearance=").flatMap(AuroraDesign.Appearance.init(rawValue:))
    ?? configured { $0.appearance }.flatMap(AuroraDesign.Appearance.init(rawValue:))

  static let productName = AuroraDesign.Copy.productName(flavour)

  /// The system being installed, as people know it ("Fedora Remix"). A
  /// chooser title such as "Aurora, based on Debian testing" reads as the
  /// startup name, "Aurora Debian Testing", on every page. Where the person
  /// must pick the volume itself, the pages use `DestinationVolume.name`.
  static let systemName: String = InstallConfiguration.systemDisplayName(
    previewDistribution
      ?? configured { $0.distributionName }.flatMap {
        InstallConfiguration.isDisplayName($0, limit: 80) ? $0 : nil
      }
      ?? (flavour == .aurora
        ? RecoveryActions.volumeName : AuroraDesign.Copy.defaultSystemName(flavour)))

  /// The channel pill, or nil on the stable channel.
  static let channel: String? = AuroraDesign.Copy.channelLabel(
    previewValue("--preview-channel=")
      ?? configured { $0.channel }.flatMap {
        InstallConfiguration.isDisplayName($0, limit: 24) ? $0 : nil
      })

  /// Applies the appearance and flavour once, before any window exists.
  static func apply() {
    AuroraStyle.flavour = flavour
    let name: NSAppearance.Name = appearance == .light ? .aqua : .darkAqua
    NSApp.appearance = NSAppearance(named: name)
  }

  /// The masthead mark: the Aurora mark, or the Omarchy logo when the
  /// Omarchy flavour's asset is bundled.
  static let mark: NSImage? = {
    switch flavour {
    // Non-fatal: window-state tests run without the app bundle's resources.
    case .aurora: return image("AuroraLogo")
    case .omarchy: return image("OmarchyLogo")
    }
  }()

  static func image(_ name: String, subdirectory: String? = nil) -> NSImage? {
    guard
      let url = Bundle.main.url(
        forResource: name, withExtension: "png", subdirectory: subdirectory),
      let image = NSImage(contentsOf: url)
    else { return nil }
    image.isTemplate = false
    return image
  }

  /// Distribution logo for the Complete screen when bundled in DistributionLogos/.
  static func distributionMark(dark: Bool) -> NSImage? {
    let lower = systemName.lowercased()
    let logo: String?
    if lower.contains("fedora") {
      logo = "fedora"
    } else if lower.contains("arch") || lower.contains("alarm") {
      logo = "arch"
    } else if lower.contains("nix") {
      logo = "nixos"
    } else if lower.contains("debian") {
      logo = "debian"
    } else if lower.contains("ubuntu") {
      logo = "ubuntu"
    } else if lower.contains("omarchy") {
      logo = "omarchy"
    } else {
      logo = nil
    }
    guard let logo else { return nil }
    if dark,
      let darkImg = image(logo + "-dark@2x", subdirectory: "DistributionLogos")
        ?? image(logo + "-dark", subdirectory: "DistributionLogos")
    {
      return darkImg
    }
    return image(logo + "@2x", subdirectory: "DistributionLogos")
      ?? image(logo, subdirectory: "DistributionLogos")
  }

  static let machine: (name: String, chip: String) = {
    if let value = previewValue("--preview-machine="), let bar = value.firstIndex(of: "|") {
      return (String(value[..<bar]), String(value[value.index(after: bar)...]))
    }
    return RecoveryMachine.read()
  }()

  private static var previewDistribution: String? {
    guard let id = previewValue("--preview-distro=") else { return nil }
    return [
      "fedora": "Fedora Remix", "arch": "Arch Linux ARM", "nixos": "NixOS",
      "debian": "Debian Testing",
      "omarchy": "Omarchy",
    ][id]
  }

  private static func configured(_ value: (InstallConfiguration) -> String?) -> String? {
    (try? RecoveryActions.configuration.get()).flatMap(value)
  }

  private static func previewValue(_ prefix: String) -> String? {
    guard RecoveryActions.isPreview,
      let argument = CommandLine.arguments.first(where: { $0.hasPrefix(prefix) })
    else { return nil }
    let value = String(argument.dropFirst(prefix.count))
    return value.isEmpty ? nil : value
  }
}

/// This Mac's marketing name and chip, read from the device tree
/// ("MacBook Air (13-inch, M2, 2022)" gives "MacBook Air" and "Apple M2").
enum RecoveryMachine {
  static func read() -> (name: String, chip: String) {
    let product = productName()
    return (name(from: product) ?? "Mac", chip(from: product) ?? cpuBrand() ?? "Apple silicon")
  }

  static func name(from product: String?) -> String? {
    guard let product, !product.isEmpty else { return nil }
    let name = product.components(separatedBy: " (").first ?? product
    return name.isEmpty ? nil : name
  }

  static func chip(from product: String?) -> String? {
    guard let product, let open = product.firstIndex(of: "("),
      let close = product.lastIndex(of: ")"), open < close
    else { return nil }
    let parts = product[product.index(after: open)..<close].components(separatedBy: ", ")
    for part in parts {
      let scalars = Array(part.unicodeScalars)
      if scalars.count >= 2, scalars[0] == "M", CharacterSet.decimalDigits.contains(scalars[1]) {
        return "Apple " + part
      }
    }
    return nil
  }

  private static func productName() -> String? {
    let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
    guard entry != 0 else { return nil }
    defer { IOObjectRelease(entry) }
    guard
      let data = IORegistryEntryCreateCFProperty(
        entry, "product-name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data
    else { return nil }
    let bytes = data.prefix { $0 != 0 }
    return String(data: Data(bytes), encoding: .utf8)
  }

  private static func cpuBrand() -> String? {
    var size = 0
    guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 else {
      return nil
    }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 else {
      return nil
    }
    return buffer.withUnsafeBufferPointer { pointer in
      pointer.baseAddress.map { String(cString: $0) }
    }
  }
}
