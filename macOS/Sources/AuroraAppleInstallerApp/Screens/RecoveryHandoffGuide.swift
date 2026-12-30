import AppKit
import CoreImage
import SwiftUI

/// Offline QR code renderer and visual Startup Options / Recovery diagram for
/// `RecoveryHandoffView`. Generating the QR code locally via CoreImage avoids
/// any network dependency and keeps the steps scannable in both appearances.
enum RecoveryGuideQRCode {
  static let guideURL = URL(string: "https://aurorasilicon.org/docs/recovery/")!

  /// Renders a crisp black-on-white QR code with a 4-module quiet zone so phone
  /// cameras decode it reliably on light and dark macOS surfaces alike.
  nonisolated static func image(
    for url: URL, scale: Int = 8, quietZoneModules: Int = 4
  ) -> NSImage? {
    guard scale > 0, quietZoneModules >= 0,
      let filter = CIFilter(name: "CIQRCodeGenerator")
    else { return nil }
    filter.setValue(Data(url.absoluteString.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let output = filter.outputImage else { return nil }

    let extent = output.extent.integral
    let moduleWidth = Int(extent.width)
    let moduleHeight = Int(extent.height)
    guard moduleWidth > 0, moduleHeight > 0 else { return nil }

    let ciContext = CIContext(options: [.useSoftwareRenderer: true])
    guard let rawCGImage = ciContext.createCGImage(output, from: extent) else { return nil }

    let totalWidth = (moduleWidth + quietZoneModules * 2) * scale
    let totalHeight = (moduleHeight + quietZoneModules * 2) * scale
    guard
      let bitmap = CGContext(
        data: nil, width: totalWidth, height: totalHeight, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }

    bitmap.interpolationQuality = .none
    bitmap.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    bitmap.fill(CGRect(x: 0, y: 0, width: totalWidth, height: totalHeight))
    bitmap.draw(
      rawCGImage,
      in: CGRect(
        x: quietZoneModules * scale, y: quietZoneModules * scale,
        width: moduleWidth * scale, height: moduleHeight * scale))

    guard let padded = bitmap.makeImage() else { return nil }
    return NSImage(cgImage: padded, size: NSSize(width: totalWidth, height: totalHeight))
  }
}

/// Crisp, fixed-size QR code tile pointing to the phone-friendly Recovery guide.
struct RecoveryGuideQRCodeView: View {
  let url: URL
  var size: CGFloat = 58

  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorSchemeContrast) private var contrast

  private var qrImage: NSImage? { RecoveryGuideQRCode.image(for: url) }

  var body: some View {
    Group {
      if let qrImage {
        Image(nsImage: qrImage)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
      } else {
        Image(systemName: "qrcode")
          .font(.system(size: size * 0.6))
          .foregroundStyle(.black)
      }
    }
    .frame(width: size, height: size)
    .background(Color.white)
    .clipShape(RoundedRectangle(cornerRadius: InstallerTheme.controlRadius, style: .continuous))
    .overlay(
      RoundedRectangle(cornerRadius: InstallerTheme.controlRadius, style: .continuous)
        .strokeBorder(
          contrast == .increased
            ? flavour.palette.strongBorder.color : flavour.palette.border.color,
          lineWidth: contrast == .increased ? 1.5 : 1)
    )
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("QR code for Recovery steps at \(url.absoluteString)")
    .accessibilityIdentifier("handoff-guide-qr")
  }
}

/// Compact schematic of Startup Options followed by Finish Installation, shown
/// directly beneath the power-button illustration so people see what to click
/// before their Mac shuts down.
struct RecoveryStepDiagram: View {
  let targetName: String

  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorSchemeContrast) private var contrast

  var body: some View {
    HStack(spacing: Space.s) {
      volumeTile(
        label: "Macintosh HD", selected: false, systemImage: "internaldrive")
      volumeTile(
        label: targetName, selected: true, systemImage: "internaldrive.fill")
      Image(systemName: "chevron.right")
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(flavour.palette.secondaryText.color)
      finishBadge
    }
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      "Startup Options preview: select \(targetName), click Continue, then choose Finish Installation"
    )
    .accessibilityIdentifier("handoff-recovery-diagram")
  }

  private func volumeTile(label: String, selected: Bool, systemImage: String) -> some View {
    VStack(spacing: 3) {
      Image(systemName: systemImage)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(
          selected ? flavour.palette.accent.color : flavour.palette.secondaryText.color)
      Text(label)
        .font(.system(size: 9.5, weight: selected ? .semibold : .regular))
        .foregroundStyle(
          selected ? flavour.palette.text.color : flavour.palette.secondaryText.color
        )
        .lineLimit(1)
        .truncationMode(.tail)
      if selected {
        Text("Continue")
          .font(.system(size: 8.5, weight: .semibold))
          .foregroundStyle(flavour.palette.onAccent.color)
          .padding(.horizontal, 6)
          .padding(.vertical, 1.5)
          .background(
            Capsule().fill(flavour.palette.accent.color)
          )
      } else {
        Text("Skip")
          .font(.system(size: 8.5, weight: .regular))
          .foregroundStyle(flavour.palette.secondaryText.color.opacity(0.65))
          .padding(.vertical, 1.5)
      }
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 4)
    .frame(maxWidth: .infinity)
    .background(
      RoundedRectangle(cornerRadius: InstallerTheme.controlRadius, style: .continuous)
        .fill(
          selected
            ? flavour.palette.accent.color.opacity(0.12)
            : flavour.palette.raised.color.opacity(0.6))
    )
    .overlay(
      RoundedRectangle(cornerRadius: InstallerTheme.controlRadius, style: .continuous)
        .strokeBorder(
          selected
            ? flavour.palette.accent.color
            : (contrast == .increased
              ? flavour.palette.strongBorder.color : flavour.palette.border.color),
          lineWidth: selected ? 1.25 : 0.75)
    )
    .opacity(selected ? 1 : 0.75)
  }

  private var finishBadge: some View {
    VStack(spacing: 3) {
      Image(systemName: "checkmark.shield.fill")
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(flavour.palette.accent.color)
      Text("Finish Installation")
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(flavour.palette.text.color)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
      Text("Sign in")
        .font(.system(size: 8.5, weight: .regular))
        .foregroundStyle(flavour.palette.secondaryText.color)
        .padding(.vertical, 1.5)
    }
    .padding(.horizontal, 6)
    .padding(.vertical, 4)
    .frame(maxWidth: .infinity)
    .background(
      RoundedRectangle(cornerRadius: InstallerTheme.controlRadius, style: .continuous)
        .fill(flavour.palette.raised.color)
    )
    .overlay(
      RoundedRectangle(cornerRadius: InstallerTheme.controlRadius, style: .continuous)
        .strokeBorder(
          contrast == .increased
            ? flavour.palette.strongBorder.color : flavour.palette.border.color,
          lineWidth: contrast == .increased ? 1.25 : 0.75)
    )
  }
}
