import AppShared
import SwiftUI
import Testing
import UIKit

@MainActor
@Observable
final class Box<Value> {
  var value: Value
  init(_ value: Value) { self.value = value }

  var binding: Binding<Value> {
    Binding(get: { self.value }, set: { self.value = $0 })
  }
}

/// Puts a SwiftUI view on screen in its own window and drives it through UIKit.
@MainActor
final class ViewHost {
  private let window: UIWindow

  init(_ view: some View) async throws {
    let scene = try await Self.activeScene()
    window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: view)
    window.makeKeyAndVisible()
  }

  /// The app may still be launching when the first test starts.
  private static func activeScene() async throws -> UIWindowScene {
    for _ in 0..<100 {
      let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      if let scene = scenes.first(where: { $0.activationState == .foregroundActive }) {
        return scene
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    let states = UIApplication.shared.connectedScenes.map(\.activationState.rawValue)
    return try #require(nil, "no active scene, nothing would be rendered: \(states)")
  }

  isolated deinit {
    window.isHidden = true
    window.rootViewController = nil
  }

  /// Lets `.task` and `onChange` run.
  func settle(_ duration: Duration = .milliseconds(700)) async {
    try? await Task.sleep(for: duration)
  }

  func all<V: UIView>(_: V.Type) -> [V] {
    func walk(_ view: UIView) -> [V] {
      (view as? V).map { [$0] } ?? view.subviews.flatMap(walk)
    }
    return walk(window)
  }

  /// The text fields on screen, top to bottom.
  var textFields: [UITextField] {
    all(UITextField.self)
      .filter { !($0 is UISearchTextField) && $0.isVisible }
      .sorted { $0.screenFrame.minY < $1.screenFrame.minY }
  }

  func type(_ text: String, into field: UITextField) async {
    field.becomeFirstResponder()
    await settle(.milliseconds(300))
    for character in text {
      field.insertText(String(character))
      await settle(.milliseconds(50))
    }
  }

  func clear(_ field: UITextField) async {
    field.becomeFirstResponder()
    await settle(.milliseconds(300))
    for _ in 0..<(field.text ?? "").count {
      field.deleteBackward()
      await settle(.milliseconds(50))
    }
  }

  /// The form rows of the frontmost screen, top to bottom.
  var rows: [UICollectionViewCell] {
    (all(UICollectionView.self).last { $0.isVisible }?.visibleCells ?? [])
      .filter { !$0.frame.isEmpty }
      .sorted { $0.frame.minY < $1.frame.minY }
  }

  /// Selects a row, which follows its navigation link.
  func tap(row index: Int) async throws {
    let list = try #require(all(UICollectionView.self).last { $0.isVisible })
    try #require(rows.indices.contains(index))
    let path = try #require(list.indexPath(for: rows[index]))
    list.selectItem(at: path, animated: false, scrollPosition: [])
    list.delegate?.collectionView?(list, didSelectItemAt: path)
    await settle(.seconds(1))
  }

  /// Runs a row's destructive swipe action. Needs ``withAccessibility(_:)``.
  func delete(_ row: UICollectionViewCell) throws {
    func actions(_ element: NSObject) -> [UIAccessibilityCustomAction] {
      let children =
        ((element as? UIView)?.subviews ?? [])
        + ((element.accessibilityElements as? [NSObject]) ?? [])
      return (element.accessibilityCustomActions ?? []) + children.flatMap(actions)
    }
    let found = actions(row)
    let action = try #require(found.first, "row has no swipe action")
    _ = action.actionHandler?(action)
  }
}

/// SwiftUI vends accessibility elements, and with them the swipe actions, only
/// while automation is enabled. The flag is device-wide, so it is put back.
@MainActor
func withAccessibility(_ body: () async throws -> Void) async throws {
  let library = try #require(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
  let get = try #require(dlsym(library, "_AXSAutomationEnabled"))
  let set = try #require(dlsym(library, "_AXSSetAutomationEnabled"))
  let isEnabled = unsafeBitCast(get, to: (@convention(c) () -> Int32).self)
  let setEnabled = unsafeBitCast(set, to: (@convention(c) (Int32) -> Void).self)
  let previous = isEnabled()
  setEnabled(1)
  defer { setEnabled(previous) }
  try await body()
}

extension UIView {
  fileprivate var screenFrame: CGRect { convert(bounds, to: nil) }

  fileprivate var isVisible: Bool {
    guard let window else { return false }
    return screenFrame.intersects(window.bounds)
      && sequence(first: self, next: \.superview).allSatisfy { !$0.isHidden && $0.alpha > 0.01 }
  }
}
