/// Whether Remove macOS is available. The Recovery package compiles this same
/// file through a symlink, so the installer's Single Boot presentation and
/// Recovery's destructive action share one gate.
///
/// Keep this off until issue #423 is fixed and verified on hardware.
public enum MacOSRemovalFeature {
  #if AURORA_EXPERIMENTAL_WHOLE_DISK
    public static let isEnabled = true
  #else
    public static let isEnabled = false
  #endif
}
