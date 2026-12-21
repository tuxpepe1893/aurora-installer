#if os(macOS)
  extension PlainLanguage {
    public static let installStatsTitle = "Share anonymous install statistics"
    public static let installStatsShow = "Show what will be sent"
    public static let installStatsSheetTitle = "What will be sent"
    public static let installStatsSheetBody =
      "If you turn this on, the installer sends Aurora Silicon this report when the installation finishes or fails. It helps us see which Macs and systems people use, and where installs go wrong."
    /// `system` is the chosen system's name, such as "Fedora".
    public static func installStatsFirstBoot(_ system: String) -> String {
      "\(system) sends one more after it first starts: whether it reached the desktop and how long that took, how many services failed, any setup step that failed, and your boot software versions. It also sends a short one for each setup step that fails."
    }
    public static let installStatsNever =
      "Never sent: serial numbers, your name, your computer’s name, your disk’s real size, error messages or logs. We don’t log or store your IP address. A report adds to our totals and is then discarded."
    public static let installStatsPrivacyLink = "Privacy details"
    public static let installStatsPrivacyURL =
      "https://github.com/aurora-silicon/telemetry/blob/main/PRIVACY.md"
    public static let installStatsDone = "Done"
  }
#endif
