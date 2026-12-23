//
//  ManageView.swift
//  swift-paperless
//
//  Created by Paul Gessinger on 29.04.23.
//

import AppShared
import DataModel
import Networking
import SwiftUI
import os

public struct HierarchyNode<Element: Hashable & Identifiable & Sendable>: Hashable, Identifiable,
  Sendable
{
  public var element: Element
  public var children: [HierarchyNode<Element>]?

  public var id: Element.ID { element.id }
}

public protocol ManagerModel: Sendable {
  associatedtype Element: Hashable, Identifiable, Sendable, LocalizedResource
  associatedtype ProtoElement: Sendable

  init(store: DocumentStore)

  /// The store's elements. Changes are detected by comparing these, which is
  /// cheap as long as nothing changed.
  @MainActor
  var source: [UInt: Element] { get }

  /// The elements in display order.
  @MainActor
  func load() -> [Element]

  /// Optional hierarchical view of `elements`. Return `nil` for a flat list.
  /// When non-nil, `ManageView` renders an outline; the flattened set must
  /// match `elements` so search and delete keep working.
  @MainActor
  func hierarchy(of elements: [Element]) -> [HierarchyNode<Element>]?

  func update(_ element: Element) async throws
  func create(_ element: ProtoElement) async throws -> Element
  func delete(_ element: Element) async throws

  @MainActor
  var permissions: UserPermissions.PermissionSet { get }
}

extension ManagerModel {
  @MainActor
  public func hierarchy(of elements: [Element]) -> [HierarchyNode<Element>]? { nil }
}

public protocol RowViewProtocol: View {
  associatedtype Element: Sendable

  @MainActor
  init(element: Element)
}

public protocol EditViewProtocol: View {
  associatedtype Element: Sendable

  @MainActor
  init(element: Element, onSave: ((Element) throws -> Void)?)
}

public protocol CreateViewProtocol: View {
  associatedtype Element: Sendable

  @MainActor
  init(onSave: @escaping (Element) throws -> Void)
}

public protocol ManagerProtocol {
  associatedtype Model: ManagerModel
  associatedtype RowView: RowViewProtocol where RowView.Element == Model.Element
  associatedtype EditView: EditViewProtocol where EditView.Element == Model.Element
  associatedtype CreateView: CreateViewProtocol where CreateView.Element == Model.ProtoElement

  static var elementName: KeyPath<Model.Element, String> { get }

  /// What to ask before deleting `element`. `nil` deletes right away.
  @MainActor
  static func deleteConfirmation(for element: Model.Element) -> DeleteConfirmation?
}

extension ManagerProtocol {
  @MainActor
  public static func deleteConfirmation(for _: Model.Element) -> DeleteConfirmation? { nil }
}

public struct DeleteConfirmation {
  var title: LocalizedStringResource
  var message: LocalizedStringResource
}

public struct ManageView<Manager>: View where Manager: ManagerProtocol {
  public typealias Element = Manager.Model.Element

  @EnvironmentObject public var errorController: ErrorController
  @Environment(DocumentStore.self) public var store
  @Environment(\.editMode) private var editMode

  @State public var model: Manager.Model?

  @State private var elements: [Element] = []
  @State private var hierarchy: [HierarchyNode<Element>]? = nil
  @State private var expanded = Set<Element.ID>()

  @State private var searchText = ""

  /// The element whose row asks for confirmation.
  @State private var confirmingDelete: Element?

  public init() {}

  public struct Edit: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var errorController: ErrorController
    var model: Manager.Model

    var element: Element

    var onSave: ((Element) async throws -> Void)

    private func onSaveInternal(_ element: Element) throws {
      Task {
        do {
          try await onSave(element)
          dismiss()
        } catch {
          Logger.shared.error("Failed to save \(Element.self): \(error)")
          errorController.push(mutationError: error)
        }
      }
    }

    public var body: some View {
      Manager.EditView(element: element, onSave: onSaveInternal)
        .disabled(!model.permissions.test(.change))
    }
  }

  public struct Create: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var errorController: ErrorController
    var model: Manager.Model

    var onSave: () -> Void

    public var body: some View {
      Manager.CreateView(onSave: { newElement in
        Task {
          do {
            _ = try await model.create(newElement)
            onSave()
            dismiss()
          } catch {
            errorController.push(mutationError: error)
          }
        }

      })
    }
  }

  /// One level of the outline. Each level is its own `ForEach` because
  /// `OutlineGroup` has no `onDelete`, which provides the edit mode delete controls.
  private struct OutlineLevel<Row: View>: View {
    var nodes: [HierarchyNode<Element>]
    @Binding var expanded: Set<Element.ID>
    var onDelete: (([Element]) -> Void)?
    @ViewBuilder var row: (Element) -> Row

    private func isExpanded(_ id: Element.ID) -> Binding<Bool> {
      Binding {
        expanded.contains(id)
      } set: { isExpanded in
        if isExpanded {
          expanded.insert(id)
        } else {
          expanded.remove(id)
        }
      }
    }

    var body: some View {
      ForEach(nodes) { node in
        if let children = node.children {
          DisclosureGroup(isExpanded: isExpanded(node.id)) {
            OutlineLevel(nodes: children, expanded: $expanded, onDelete: onDelete, row: row)
          } label: {
            row(node.element)
          }
        } else {
          row(node.element)
        }
      }
      .if(onDelete != nil) {
        $0.onDelete { offsets in
          onDelete?(offsets.map { nodes[$0].element })
        }
      }
    }
  }

  public func filter(element: Element) -> Bool {
    if searchText.isEmpty { return true }
    if element[keyPath: Manager.elementName].range(of: searchText, options: .caseInsensitive) != nil
    {
      return true
    } else {
      return false
    }
  }

  private func refresh() async {
    let announcedOffline = errorController.noteOfflineIfNeeded()
    do {
      try await store.sync(userInitiated: true)
      if let model {
        withAnimation {
          elements = model.load()
          hierarchy = model.hierarchy(of: elements)
        }
      }
    } catch {
      if !announcedOffline {
        errorController.push(readError: error)
      }
    }
  }

  private var noElementsView: some View {
    ContentUnavailableView(
      String(localized: .app(.noElementsFound)),
      systemImage: "exclamationmark.magnifyingglass",
      description: Text(Element.localizedNamePlural))
  }

  private var noPermissionsView: some View {
    ContentUnavailableView(
      String(localized: .permissions(.noViewPermissionsDisplayTitle)),
      systemImage: "lock.fill",
      description: Text(Element.localizedNoViewPermissions))
  }

  private func test(_ operation: UserPermissions.Operation) -> Bool {
    model?.permissions.test(operation) ?? false
  }

  private var permissions: UserPermissions.PermissionSet {
    model?.permissions ?? .empty
  }

  private func reloadElements() {
    guard let model else { return }
    elements = model.load()
    hierarchy = model.hierarchy(of: elements)
  }

  /// Deletes `targets`, or asks first if the manager wants that.
  private func requestDelete(_ targets: [Element], model: Manager.Model) {
    // Swipe and edit mode both delete a single row at a time.
    if let target = targets.first, Manager.deleteConfirmation(for: target) != nil {
      confirmingDelete = target
    } else {
      Task { await delete(targets, model: model) }
    }
  }

  /// Deletes `targets` in order. Rows leave the list only once their delete
  /// succeeds; a failed delete keeps its row and shows the error toast.
  private func delete(_ targets: [Element], model: Manager.Model) async {
    var deleted = Set<Element.ID>()
    for element in targets {
      do {
        try await model.delete(element)
        deleted.insert(element.id)
      } catch {
        Logger.shared.error("Error deleting element: \(error)")
        errorController.push(mutationError: error)
      }
    }
    guard !deleted.isEmpty else { return }

    // `load()` can still return a deleted element here: the projection receives
    // the delete on a later main-actor hop than the one resuming this task.
    withAnimation {
      elements.removeAll { deleted.contains($0.id) }
      hierarchy = model.hierarchy(of: elements)
    }
  }

  @ViewBuilder
  private func elementLink(_ element: Element, model: Manager.Model) -> some View {
    NavigationLink {
      Edit(model: model, element: element) { element in
        guard model.permissions.test(.change) else {
          Logger.shared.info(
            "Silently not saving from edit view: this likely indicates a button is active that shouldn't be"
          )
          return
        }

        try await model.update(element)

        // The store is the source of truth, including any side effects on
        // other elements (e.g. parent reassignments). Reload everything
        // so the hierarchy and rows stay in sync.
        await MainActor.run { reloadElements() }
      }
    } label: {
      Manager.RowView(element: element)
    }
    .swipeActions(edge: .trailing) {
      if test(.delete) {
        // Not `role: .destructive`: `List` hides a row when its destructive action
        // runs and doesn't bring it back unless the view updates, which a failed
        // delete doesn't cause. This action also replaces the `onDelete` swipe.
        Button {
          requestDelete([element], model: model)
        } label: {
          Label(String(localized: .app(.delete)), systemImage: "trash")
        }
        .tint(.red)
      }
    }
    .modifier(
      DeleteConfirmationModifier(
        confirmation: Manager.deleteConfirmation(for: element),
        isPresented: Binding {
          confirmingDelete?.id == element.id
        } set: { presented in
          if !presented, confirmingDelete?.id == element.id { confirmingDelete = nil }
        },
        onConfirm: { Task { await delete([element], model: model) } }))
  }

  public var body: some View {
    let displayElements = elements.filter { filter(element: $0) }
    let useHierarchy = hierarchy != nil && searchText.isEmpty
    List {
      if let model {
        if !model.permissions.test(.view) {
          noPermissionsView
        } else if elements.isEmpty, searchText.isEmpty {
          noElementsView
        } else if useHierarchy, let hierarchy {
          OutlineLevel(
            nodes: hierarchy,
            expanded: $expanded,
            onDelete: test(.delete)
              ? { targets in requestDelete(targets, model: model) } : nil
          ) { element in
            elementLink(element, model: model)
          }
        } else {
          if !displayElements.isEmpty {
            ForEach(displayElements) { element in
              elementLink(element, model: model)
            }
            // Provides the edit mode delete controls.
            .if(test(.delete)) {
              $0.onDelete { offsets in
                let targets = offsets.map { displayElements[$0] }
                requestDelete(targets, model: model)
              }
            }
          }
        }
      }
    }
    .animation(.spring(duration: 0.1), value: displayElements)
    .animation(.spring, value: permissions)
    .animation(.default, value: editMode?.wrappedValue)
    .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always))

    .navigationBarTitleDisplayMode(.large)

    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        NavigationLink {
          if let model {
            Create(model: model) {
              Task {
                await refresh()
              }
            }
          }
        } label: {
          Image(systemName: "plus")
            .accessibilityLabel(String(localized: .app(.add)))
        }
        .disabled(!test(.add))

      }

      if #available(iOS 26.0, *) {
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
      }

      ToolbarItem(placement: .topBarTrailing) {
        CustomEditButton()
          .disabled(!test(.change))
      }
    }

    .refreshable {
      await Task { await refresh() }.value
    }

    // Writes and syncs reach the store on a later main-actor hop.
    .onChange(of: model?.source) {
      withAnimation { reloadElements() }
    }

    .task {
      if model == nil {
        model = Manager.Model(store: store)
        elements = model!.load()
        hierarchy = model!.hierarchy(of: elements)
      }
    }
  }
}

/// Attached to the row, so that the dialog's popover points at it.
private struct DeleteConfirmationModifier: ViewModifier {
  let confirmation: DeleteConfirmation?
  @Binding var isPresented: Bool
  let onConfirm: () -> Void

  func body(content: Content) -> some View {
    if let confirmation {
      content.confirmationDialog(Text(confirmation.title), isPresented: $isPresented) {
        Button(role: .destructive, action: onConfirm) {
          Text(confirmation.title)
        }
        Button(role: .cancel) {
        } label: {
          Text(.app(.cancel))
        }
      } message: {
        Text(confirmation.message)
      }
    } else {
      content
    }
  }
}

private struct Container<M: ManagerProtocol>: View {
  @State public var store = DocumentStore.preview()
  @StateObject public var errorController = ErrorController()

  public var body: some View {
    NavigationStack {
      ManageView<M>()
        .navigationTitle("Title")
    }
    .environment(store)
    .task {
      try? await store.sync()
    }
  }
}

#Preview("TagManageView") {
  Container<TagManager>()
}

#Preview("CorrespondentManageView") {
  Container<CorrespondentManager>()
}
