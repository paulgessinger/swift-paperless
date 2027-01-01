import AppShared
import SwiftUI
import VisionKit
import os

/// The system's document camera.
public struct DocumentScannerView: UIViewControllerRepresentable {
  @Binding public var isPresented: Bool
  /// Called with the pages as JPEG files in a directory the caller removes.
  public let onCompletion: @Sendable (_ result: Result<[URL], any Error>) -> Void

  public init(
    isPresented: Binding<Bool>,
    onCompletion: @escaping @Sendable (_ result: Result<[URL], any Error>) -> Void
  ) {
    self._isPresented = isPresented
    self.onCompletion = onCompletion
  }

  @MainActor
  public static var isAvailable: Bool {
    get async {
      await DocumentCamera.isAvailable
    }
  }

  public class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
    @Binding var isPresented: Bool
    let completionHandler: @Sendable (_ result: Result<[URL], any Error>) -> Void

    init(
      isPresented: Binding<Bool>,
      onCompletion: @Sendable @escaping (_ result: Result<[URL], any Error>) -> Void
    ) {
      _isPresented = isPresented
      completionHandler = onCompletion
    }

    public func documentCameraViewController(
      _: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan
    ) {
      Logger.shared.notice("Document scanner receives scan")
      do {
        let urls = try Self.write(scan)

        isPresented = false
        Task { [completionHandler = self.completionHandler] in
          Logger.shared.notice("Scan of \(urls.count) page(s) written")
          completionHandler(.success(urls))
        }
      } catch {
        isPresented = false
        Task { [completionHandler = self.completionHandler] in
          Logger.shared.error("Writing the scan failed: \(error)")
          completionHandler(.failure(error))
        }
      }
    }

    /// Writes the pages as JPEGs, one at a time, into a directory of their own.
    private static func write(_ scan: VNDocumentCameraScan) throws -> [URL] {
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("scan-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let name = formattedImportFilename()
      return try (0..<scan.pageCount).map { index in
        try autoreleasepool {
          guard let data = scan.imageOfPage(at: index).jpegData(compressionQuality: 0.9) else {
            throw DocumentImportError.pdfCreatePageFailed
          }
          // The document takes its title from the first page.
          let url = directory.appendingPathComponent(index == 0 ? name : "\(name) \(index + 1)")
            .appendingPathExtension("jpg")
          try data.write(to: url)
          return url
        }
      }
    }

    public func documentCameraViewControllerDidCancel(_: VNDocumentCameraViewController) {
      isPresented = false
    }

    public func documentCameraViewController(
      _: VNDocumentCameraViewController, didFailWithError error: any Error
    ) {
      Logger.shared.notice("Document scanner receives error")
      isPresented = false
      Task { [completionHandler = self.completionHandler] in
        Logger.shared.error("Document scanner error: \(error)")
        completionHandler(.failure(error))
      }
    }
  }

  public func makeCoordinator() -> Coordinator {
    Coordinator(isPresented: $isPresented, onCompletion: onCompletion)
  }

  public func makeUIViewController(context: Context) -> some UIViewController {
    let vc = VNDocumentCameraViewController()
    vc.delegate = context.coordinator
    return vc
  }

  public func updateUIViewController(_: UIViewControllerType, context _: Context) {}
}
