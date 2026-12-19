import Persistence

extension PendingImportRecord {
  /// `sourceApp` of an import the network scanner made. Its origin is
  /// `scanner`, like the camera scanner's.
  public static let networkScannerSource = "network-scanner"

  /// What an accepted upload of this import counts as.
  public var uploadedFeature: TelemetryFeature {
    switch origin {
    case .app, .intent: .importUploaded
    case .shareExtension: .shareExtensionUploaded
    case .scanner:
      sourceApp == Self.networkScannerSource ? .networkScanUploaded : .scanUploaded
    }
  }
}
